package profiler;

import compiler.core.InternalError;
import profiler.ProfilerSession.ProfileAggregate;
import profiler.ProfilerSession.ProfileLeaf;
import profiler.ProfilerSession.ProfileStack;
import profiler.ProfilerSession.ProfilerSessionState;
import runtime.DynamicAccess;
import std.Int64;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;

/** Thread-safe editor-facing owner for one remote HLDI profiling session. */
class ProfilerService {
	final mutex = new Mutex();
	final wake = new Semaphore(0);
	final stopped = new Semaphore(0);
	var session:Null<ProfilerSession>;
	var emitter:Null<(Dynamic) -> Void>;
	var workerStarted = false;
	var stopping = false;
	var pollIntervalSeconds = 0.1;
	var notificationSequence = 0;
	var maxEntries = 100;
	var emittedMetadataChanges = 0;
	var timelineEpoch = 0;
	var emittedTimelineSequence = 0;
	var emittedGcTimestamp = -1.0;
	var emittedAllocationSequence = 0;
	final emittedTimelineStacks = new Map<String, Bool>();
	final viewModel = new ProfilerViewModel();
	// The timeline sequence through which the view model has merged the session's stacks.
	var viewSequence = 0;

	public function new() {}

	public function setEmitter(@:escaping emitter:(Dynamic) -> Void):Void
		this.emitter = emitter;

	public function execute(command:String, arguments:Array<Dynamic>):Dynamic {
		var options:Dynamic = arguments.length == 0 || arguments[0] == null ? {} : arguments[0];
		mutex.acquire();
		try {
			var result = switch command {
				case "haxeon.profiler.connect": connect(options);
				case "haxeon.profiler.start": start(options);
				case "haxeon.profiler.pause": pause();
				case "haxeon.profiler.poll": poll();
				case "haxeon.profiler.reset": reset();
				case "haxeon.profiler.snapshot": currentSnapshot();
				case "haxeon.profiler.captureStart": captureStart(options);
				case "haxeon.profiler.captureStop": captureStop();
				case "haxeon.profiler.disconnect": disconnect();
				default: throw new InternalError('Unknown Haxeon profiler command "$command"');
			};
			mutex.release();
			return result;
		} catch (error:Exception) {
			mutex.release();
			throw error;
		}
	}

	public function close():Void {
		mutex.acquire();
		if (stopping) {
			mutex.release();
			return;
		}
		stopping = true;
		if (session != null) {
			session.close();
			session = null;
		}
		var wait = workerStarted;
		mutex.release();
		wake.release();
		if (wait)
			stopped.acquire();
	}

	function connect(options:Dynamic):Dynamic {
		if (session != null)
			session.close();
		session = null;
		var host = stringOption(options, "host", "127.0.0.1"),
			port = requiredInt(options, "port"),
			timeout = floatOption(options, "timeoutSeconds", 5.0),
			requestedMaxEntries = intOption(options, "maxEntries", 100),
			token = optionalString(options, "token");
		if (requestedMaxEntries < 1)
			throw new InternalError("Profiler maxEntries must be positive");
		var created = new ProfilerSession(new DiagnosticsClient(host, port, timeout, token));
		session = created;
		resetStreams();
		if (DynamicAccess.hasField(options, "leafCapacity"))
			created.leafCapacity = requiredInt(options, "leafCapacity");
		if (DynamicAccess.hasField(options, "eventCapacity"))
			created.eventCapacity = requiredInt(options, "eventCapacity");
		maxEntries = requestedMaxEntries;
		ensureWorker();
		return currentSnapshot();
	}

	function start(options:Dynamic):Dynamic {
		var current = requireSession(),
			rate = intOption(options, "sampleRate", 1000),
			interval = intOption(options, "pollIntervalMs", 100),
			allocationInterval = intOption(options, "allocationInterval", 0),
			sources = intOption(options, "sources", 0);
		if (interval < 10)
			throw new InternalError("Profiler polling interval must be at least 10ms");
		pollIntervalSeconds = interval / 1000.0;
		if (allocationInterval < 0)
			throw new InternalError("Profiler allocation interval must not be negative");
		if (sources < 0 || sources > 7)
			throw new InternalError("Profiler sources must be a combination of instrument (1), sampling (2) and alloc (4)");
		// Sources default to sampling, plus allocation sampling when an interval is set.
		current.start(rate, allocationInterval, sources == 0 ? null : sources);
		wake.release();
		return snapshot(current);
	}

	function pause():Dynamic {
		var current = requireSession();
		current.pause();
		// The worker pushes what the pause drained.
		wake.release();
		return snapshot(current);
	}

	function poll():Dynamic {
		var current = requireSession();
		current.poll();
		return snapshot(current);
	}

	function reset():Dynamic {
		var current = requireSession();
		current.reset();
		resetStreams();
		return snapshot(current);
	}

	function disconnect():Dynamic {
		if (session != null)
			session.close();
		session = null;
		return {state: "disconnected"};
	}

	function captureStart(options:Dynamic):Dynamic {
		var current = requireSession(),
			path = stringOption(options, "path", "");
		if (path.isEmpty())
			throw new InternalError("Profiler capture path must not be empty");
		current.startCapture(path);
		return snapshot(current);
	}

	function captureStop():Dynamic {
		var current = requireSession();
		current.stopCapture();
		return snapshot(current);
	}

	function currentSnapshot():Dynamic
		return session == null ? {
			state: "disconnected"
		} : snapshot(session);

	function run():Void {
		try {
			while (true) {
				mutex.acquire();
				var interval = pollIntervalSeconds;
				mutex.release();
				_ = wake.tryAcquire(interval);
				var message:Dynamic = null,
					changes:Array<Dynamic> = [];
				mutex.acquire();
				if (stopping) {
					mutex.release();
					break;
				}
				var output = emitter;
				// The session this pass polls, held under the lock, so a disconnect does not change it halfway.
				var current = session;
				// A stopped session still pushes once more if a pause drained samples it has not pushed.
				if (current != null && (current.state == Running || pendingPush(current)))
					try {
						if (current.state == Running)
							current.poll();
						message = snapshot(current, true);
						while (emittedMetadataChanges < current.metadataChanges.length) {
							var change = current.metadataChanges[emittedMetadataChanges++];
							changes.push({
								timestamp: change.timestamp,
								moduleId: change.moduleId,
								oldRevision: change.oldRevision,
								newRevision: change.newRevision
							});
						}
					} catch (error:Exception) {
						message = snapshot(current, true);
						DynamicAccess.setField(message, "error", '$error');
					}
				mutex.release();
				if (message != null && output != null) {
					output({method: "haxeon/profilerSnapshot", params: message});
					for (change in changes)
						output({method: "haxeon/profilerMetadataChanged", params: change});
				}
			}
		} catch (_:Exception) {}
		stopped.release();
	}

	function ensureWorker():Void {
		if (workerStarted)
			return;
		workerStarted = true;
		Thread.spawn("haxeon.profiler", () -> run());
	}

	function requireSession():ProfilerSession {
		if (session == null)
			throw new InternalError("Profiler is not connected");
		return session;
	}

	/**
		Serializes the session. Incremental snapshots are the pushed stream: they carry the timeline, counters and
		allocations since the last push, advance its cursors and take the view delta, and leave out the full
		aggregates and view. The full snapshots that answer requests leave every cursor alone, so the next push still
		carries everything since the last one; their timeline is empty and their view delta only shows what is pending.
	 **/
	function snapshot(current:ProfilerSession, incremental:Bool = false):Dynamic {
		var lastGc = current.gcStats.last(),
			metadata = current.metadata;
		var result:Dynamic = {
			sequence: ++notificationSequence,
			state: '${current.state}',
			samples: current.samples,
			instrumentedCalls: current.instrumentedCalls,
			unresolvedFrames: current.unresolvedFrames,
			bufferCapacity: Int64.toStr(current.bufferCapacity),
			bufferUsed: Int64.toStr(current.bufferUsed),
			bufferUtilization: current.bufferUtilization,
			requestedSampleRate: current.requestedSampleRate,
			metadataRefreshMs: current.metadataRefreshMs,
			sampleRecords: Int64.toStr(current.sampleRecords),
			generatedBytes: Int64.toStr(current.generatedBytes),
			sentBytes: Int64.toStr(current.sentBytes),
			stalls: Int64.toStr(current.stalls),
			malformedSegments: current.malformedSegments,
			gcSamples: current.gcSamples,
			threads: [for (threadId => name in current.threads)
				{
					id: threadId,
					name: name
				}],
			nativeSymbolCount: current.nativeSymbolCount(),
			gcStats: lastGc == null ? [] : [gcStatsValue(lastGc)],
			timeline: incremental ? timelineDelta(current) : timelineHeader(),
			metadataSchema: metadata == null ? 0 : metadata.schema,
			metadataRevisions: metadata == null ? [] : [
				for (moduleId => revision in metadata.revisions)
					{
						moduleId: moduleId, revision: revision
					}
			],
			lastError: current.lastError
		};
		var markers:Array<Dynamic> = [
			for (change in current.metadataChanges)
				{
					timestamp: change.timestamp,
					moduleId: change.moduleId,
					oldRevision: change.oldRevision,
					newRevision: change.newRevision
				}
		];
		if (!incremental) {
			DynamicAccess.setField(result, "metadataChanges", markers);
			DynamicAccess.setField(result, "functions", [
				for (aggregate in current.functionAggregates().slice(0, maxEntries))
					aggregateValue(aggregate)
			]);
			DynamicAccess.setField(result, "lines", [
				for (aggregate in current.lineAggregates().slice(0, maxEntries))
					aggregateValue(aggregate)
			]);
			DynamicAccess.setField(result, "stacks", [
				for (stack in current.stackAggregates().slice(0, maxEntries))
					stackValue(stack)
			]);
			DynamicAccess.setField(result, "leaves", [for (leaf in current.leaves) leafValue(leaf)]);
			DynamicAccess.setField(result, "events", [
				for (event in current.events)
					{
						timestamp: event.timestamp,
						threadId: event.threadId,
						eventId: event.eventId,
						payloadHex: event.payload.toHex()
					}
			]);
		}
		DynamicAccess.setField(result, "captureActive", current.captureActive());
		// Every stack reaches the view model, however many the serialized list keeps.
		viewModel.mergeStacks(current.samples, current.stacksSince(viewSequence));
		viewSequence = current.timelineSequence;
		if (!incremental)
			DynamicAccess.setField(result, "view", viewModel.state(result, markers));
		DynamicAccess.setField(result, "viewDelta", viewModel.delta(result, markers, incremental));
		return result;
	}

	/** The stream since the last push; advances the cursors. */
	function timelineDelta(current:ProfilerSession):Dynamic {
		var timeline = current.timelineSamples,
			oldest = timeline.first();
		var timelineReset = emittedTimelineSequence == 0,
			timelineGap = !timelineReset && oldest != null && oldest.sequence > emittedTimelineSequence + 1;
		if (timelineGap) {
			emittedTimelineStacks.clear();
			timelineEpoch++;
		}
		var restart = timelineReset || timelineGap;
		// Sequences are consecutive, so the first unsent sample's index follows from the oldest kept.
		var newSamples = oldest == null || restart ? timeline.toArray() : timeline.sliceFrom(emittedTimelineSequence + 1
			- oldest.sequence);
		var newStacks:Array<ProfileStack> = [];
		for (sample in newSamples)
			if (!emittedTimelineStacks.exists(sample.stackKey)) {
				emittedTimelineStacks.set(sample.stackKey, true);
				var stack = current.stack(sample.stackKey);
				if (stack != null)
					newStacks.push(stack);
			}
		// A sample the timeline did not keep is not sent later either.
		if (current.timelineSequence > emittedTimelineSequence)
			emittedTimelineSequence = current.timelineSequence;
		var gcCursor = emittedGcTimestamp,
			newGcStats = restart
				? current.gcStats.toArray() : current.gcStats.since(stats -> stats.timestamp > gcCursor);
		if (newGcStats.length > 0)
			emittedGcTimestamp = newGcStats[newGcStats.length - 1].timestamp;
		var allocations = current.allocationSamples,
			oldestAllocation = allocations.first();
		var newAllocations = (oldestAllocation == null
			|| restart) ? allocations.toArray() : allocations.sliceFrom(emittedAllocationSequence + 1
			- oldestAllocation.sequence);
		if (current.allocationSequence > emittedAllocationSequence)
			emittedAllocationSequence = current.allocationSequence;
		return {
			epoch: timelineEpoch,
			reset: restart,
			gap: timelineGap,
			fromSequence: newSamples.length == 0 ? emittedTimelineSequence : newSamples[0].sequence,
			toSequence: emittedTimelineSequence,
			samples: [for (sample in newSamples)
				{
					sequence: sample.sequence,
					timestamp: sample.timestamp,
					threadId: sample.threadId,
					stackKey: sample.stackKey
				}],
			stacks: [for (stack in newStacks) stackValue(stack)],
			counters: downsampleGc(newGcStats, 128),
			allocations: [for (sample in newAllocations)
				{
					sequence: sample.sequence,
					timestamp: sample.timestamp,
					threadId: sample.threadId,
					requested: sample.requested,
					allocated: sample.allocated,
					interval: sample.interval,
					typeKind: sample.typeKind,
					frameDetails: [for (frame in sample.frameDetails) frameValue(frame)]
				}]
		};
	}

	/** The stream's position without its data, for snapshots that must not move it. */
	function timelineHeader():Dynamic
		return {
			epoch: timelineEpoch,
			reset: emittedTimelineSequence == 0,
			gap: false,
			fromSequence: emittedTimelineSequence,
			toSequence: emittedTimelineSequence,
			samples: [],
			stacks: [],
			counters: [],
			allocations: []
		};

	/** Whether the session holds anything the last push did not carry. */
	function pendingPush(current:ProfilerSession):Bool {
		var lastGc = current.gcStats.last();
		return current.timelineSequence > emittedTimelineSequence
			|| current.allocationSequence > emittedAllocationSequence
			|| (lastGc != null && lastGc.timestamp > emittedGcTimestamp);
	}

	function resetStreams():Void {
		viewModel.reset();
		viewSequence = 0;
		emittedMetadataChanges = 0;
		timelineEpoch++;
		emittedTimelineSequence = 0;
		emittedGcTimestamp = -1.0;
		emittedAllocationSequence = 0;
		emittedTimelineStacks.clear();
	}

	static function downsampleGc(values:Array<profiler.ProfilerSession.ProfileGcStats>, limit:Int):Array<Dynamic> {
		if (values.length <= limit)
			return [for (stats in values) gcStatsValue(stats)];
		var result:Array<Dynamic> = [],
			step = (values.length - 1) / (limit - 1);
		for (index in 0...limit)
			result.push(gcStatsValue(values[Math.round(index * step)]));
		return result;
	}

	static function gcStatsValue(stats:profiler.ProfilerSession.ProfileGcStats):Dynamic
		return {
			timestamp: stats.timestamp,
			allocated: stats.allocated,
			allocations: stats.allocations,
			heap: stats.heap,
			collections: stats.collections,
			markMicros: stats.markMicros
		};

	static function aggregateValue(value:ProfileAggregate):Dynamic
		return {
			key: value.key,
			stableKey: value.stableKey,
			name: value.name,
			file: value.file,
			line: value.line,
			selfSamples: value.selfSamples,
			totalSamples: value.totalSamples,
			calls: value.calls
		};

	static function stackValue(value:ProfileStack):Dynamic
		return {
			key: value.key,
			frames: value.frames,
			frameDetails: [for (frame in value.frameDetails) frameValue(frame)],
			threadSamples: [for (threadId => samples in value.threadSamples)
				{
					threadId: threadId,
					samples: samples
				}],
			samples: value.samples
		};

	static function frameValue(frame:profiler.ProfilerSession.ProfileStackFrame):Dynamic
		return {
			key: frame.key,
			stableKey: frame.stableKey,
			name: frame.name,
			revision: frame.revision,
			file: frame.file,
			line: frame.line,
			nativeModule: frame.nativeModule,
			nativeOffset: frame.nativeOffset
		};

	static function leafValue(value:ProfileLeaf):Dynamic
		return {
			timestamp: value.timestamp,
			threadId: value.threadId,
			pc: Int64.toStr(value.address),
			offset: value.offset,
			functionName: value.functionName,
			opcodeIndex: value.opcodeIndex,
			opcode: value.opcode,
			file: value.file,
			line: value.line
		};

	static function requiredInt(options:Dynamic, name:String):Int {
		var value:Dynamic = DynamicAccess.field(options, name);
		if (!(value is Int))
			throw new InternalError('Profiler option "$name" must be an integer');
		return cast value;
	}

	static function intOption(options:Dynamic, name:String, fallback:Int):Int
		return DynamicAccess.hasField(options, name) ? requiredInt(options, name) : fallback;

	static function floatOption(options:Dynamic, name:String, fallback:Float):Float {
		if (!DynamicAccess.hasField(options, name))
			return fallback;
		var value:Dynamic = DynamicAccess.field(options, name);
		if (!(value is Float) && !(value is Int))
			throw new InternalError('Profiler option "$name" must be numeric');
		return cast value;
	}

	static function stringOption(options:Dynamic, name:String, fallback:String):String {
		if (!DynamicAccess.hasField(options, name))
			return fallback;
		var value:Dynamic = DynamicAccess.field(options, name);
		if (!(value is String))
			throw new InternalError('Profiler option "$name" must be a string');
		return cast value;
	}

	static function optionalString(options:Dynamic, name:String):Null<String> {
		if (!DynamicAccess.hasField(options, name) || DynamicAccess.field(options, name) == null)
			return null;
		var value:Dynamic = DynamicAccess.field(options, name);
		if (!(value is String))
			throw new InternalError('Profiler option "$name" must be a string');
		return cast value;
	}
}

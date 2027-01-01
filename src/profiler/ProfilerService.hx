package profiler;

import compiler.core.InternalError;
import compiler.core.JsonText;
import profiler.ProfilerSession.ProfileAllocationSample;
import profiler.ProfilerSession.ProfileGcStats;
import profiler.ProfilerSession.ProfileStack;
import profiler.ProfilerSession.ProfileTimelineSample;
import profiler.ProfilerSession.ProfilerSessionState;
import profiler.ProfilerWire.ProfilerHealth;
import std.Int64;
import std.json.JsonWriter;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;

/**
	Thread-safe editor-facing owner for one remote HLDI profiling session. Answers and notifications are JSON text
	(`ProfilerWire`), written while the lock is held: what they are written from changes with the session.
 **/
class ProfilerService {
	final mutex = new Mutex();
	final wake = new Semaphore(0);
	final stopped = new Semaphore(0);
	var session:Null<ProfilerSession>;
	var emitter:Null<(String, String) -> Void>;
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

	/** Has each notification go to `emitter`, as its method and the JSON of its parameters. */
	public function setEmitter(@:escaping emitter:(String, String) -> Void):Void
		this.emitter = emitter;

	/** The JSON answer of a `haxeon.profiler.*` command. */
	public function execute(command:String, arguments:ProfilerArguments):String {
		mutex.acquire();
		try {
			var result = switch command {
				case "haxeon.profiler.connect": connect(arguments);
				case "haxeon.profiler.start": start(arguments);
				case "haxeon.profiler.pause": pause();
				case "haxeon.profiler.poll": poll();
				case "haxeon.profiler.reset": reset();
				case "haxeon.profiler.snapshot": currentSnapshot();
				case "haxeon.profiler.captureStart": captureStart(arguments);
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

	function connect(arguments:ProfilerArguments):String {
		if (session != null)
			session.close();
		session = null;
		var options = arguments.connect();
		if (options.maxEntries < 1)
			throw new InternalError("Profiler maxEntries must be positive");
		var created = new ProfilerSession(new DiagnosticsClient(options.host, options.port, options.timeoutSeconds,
			options.token));
		session = created;
		resetStreams();
		var leafCapacity = options.leafCapacity,
			eventCapacity = options.eventCapacity;
		if (leafCapacity != null)
			created.leafCapacity = leafCapacity;
		if (eventCapacity != null)
			created.eventCapacity = eventCapacity;
		maxEntries = options.maxEntries;
		ensureWorker();
		return currentSnapshot();
	}

	function start(arguments:ProfilerArguments):String {
		var current = requireSession(),
			options = arguments.start(),
			rate = options.sampleRate,
			interval = options.pollIntervalMs,
			allocationInterval = options.allocationInterval,
			sources = options.sources;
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

	function pause():String {
		var current = requireSession();
		current.pause();
		// The worker pushes what the pause drained.
		wake.release();
		return snapshot(current);
	}

	function poll():String {
		var current = requireSession();
		current.poll();
		return snapshot(current);
	}

	function reset():String {
		var current = requireSession();
		current.reset();
		resetStreams();
		return snapshot(current);
	}

	function disconnect():String {
		if (session != null)
			session.close();
		session = null;
		return disconnected();
	}

	function captureStart(arguments:ProfilerArguments):String {
		var current = requireSession(),
			path = arguments.capturePath();
		if (path.isEmpty())
			throw new InternalError("Profiler capture path must not be empty");
		current.startCapture(path);
		return snapshot(current);
	}

	function captureStop():String {
		var current = requireSession();
		current.stopCapture();
		return snapshot(current);
	}

	function currentSnapshot():String
		return session == null ? disconnected() : snapshot(session);

	static function disconnected():String
		return JsonText.writer().beginObject().name("state").string("disconnected").endObject().toString();

	function run():Void {
		try {
			while (true) {
				mutex.acquire();
				var interval = pollIntervalSeconds;
				mutex.release();
				_ = wake.tryAcquire(interval);
				var message:Null<String> = null,
					changes:Array<String> = [];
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
							var out = JsonText.writer();
							ProfilerWire.writeMetadataChange(out, current.metadataChanges[emittedMetadataChanges++]);
							changes.push(out.toString());
						}
					} catch (error:Exception) {
						message = snapshot(current, true, '$error');
					}
				mutex.release();
				if (message != null && output != null) {
					output("haxeon/profilerSnapshot", message);
					for (change in changes)
						output("haxeon/profilerMetadataChanged", change);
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
	function snapshot(current:ProfilerSession, incremental:Bool = false, ?error:String):String {
		var lastGc = current.gcStats.last(),
			metadata = current.metadata;
		var health:ProfilerHealth = {
			bufferCapacity: Int64.toStr(current.bufferCapacity),
			bufferUsed: Int64.toStr(current.bufferUsed),
			bufferUtilization: current.bufferUtilization,
			requestedSampleRate: current.requestedSampleRate,
			metadataRefreshMs: current.metadataRefreshMs,
			stalls: Int64.toStr(current.stalls),
			sentBytes: Int64.toStr(current.sentBytes),
			malformedSegments: current.malformedSegments,
			generatedBytes: Int64.toStr(current.generatedBytes),
			gcSamples: current.gcSamples,
			threads: [for (threadId => name in current.threads)
				{
					id: threadId,
					name: name
				}],
			gcStats: lastGc == null ? [] : [lastGc],
			nativeSymbolCount: current.nativeSymbolCount()
		};
		var out = JsonText.writer();
		out.beginObject().name("sequence").int(++notificationSequence).name("state").string('${current.state}')
			.name("samples").int(current.samples).name("instrumentedCalls").int(current.instrumentedCalls)
			.name("unresolvedFrames").int(current.unresolvedFrames).name("bufferCapacity").string(health.bufferCapacity)
			.name("bufferUsed").string(health.bufferUsed).name("bufferUtilization").float(health.bufferUtilization)
			.name("requestedSampleRate").int(health.requestedSampleRate).name("metadataRefreshMs")
			.float(health.metadataRefreshMs).name("sampleRecords").string(Int64.toStr(current.sampleRecords))
			.name("generatedBytes").string(health.generatedBytes).name("sentBytes").string(health.sentBytes)
			.name("stalls").string(health.stalls).name("malformedSegments").int(health.malformedSegments)
			.name("gcSamples").int(health.gcSamples);
		ProfilerWire.writeList(out.name("threads"), health.threads, ProfilerWire.writeThread);
		out.name("nativeSymbolCount").int(health.nativeSymbolCount);
		ProfilerWire.writeList(out.name("gcStats"), health.gcStats, ProfilerWire.writeGcStats);
		if (incremental)
			writeTimelineDelta(out.name("timeline"), current);
		else
			writeTimeline(out.name("timeline"), emittedTimelineSequence == 0, false, emittedTimelineSequence, [], [],
				[],
				[]);
		out.name("metadataSchema").int(metadata == null ? 0 : metadata.schema).name("metadataRevisions").beginArray();
		if (metadata != null)
			for (moduleId => revision in metadata.revisions)
				out.beginObject().name("moduleId").string(moduleId).name("revision").int(revision).endObject();
		out.endArray().name("lastError").string(current.lastError);
		var markers = current.metadataChanges.copy();
		if (!incremental) {
			ProfilerWire.writeList(out.name("metadataChanges"), markers, ProfilerWire.writeMetadataChange);
			ProfilerWire.writeList(out.name("functions"), current.functionAggregates().slice(0, maxEntries),
				ProfilerWire.writeAggregate);
			ProfilerWire.writeList(out.name("lines"), current.lineAggregates().slice(0, maxEntries),
				ProfilerWire.writeAggregate);
			ProfilerWire.writeList(out.name("stacks"), current.stackAggregates().slice(0, maxEntries),
				ProfilerWire.writeStack);
			ProfilerWire.writeList(out.name("leaves"), current.leaves, ProfilerWire.writeLeaf);
			ProfilerWire.writeList(out.name("events"), current.events, ProfilerWire.writeEvent);
		}
		out.name("captureActive").bool(current.captureActive());
		// Every stack reaches the view model, however many the serialized list keeps.
		viewModel.mergeStacks(current.samples, current.stacksSince(viewSequence));
		viewSequence = current.timelineSequence;
		if (!incremental)
			ProfilerWire.writeViewState(out.name("view"), viewModel.state(health, markers));
		ProfilerWire.writeViewDelta(out.name("viewDelta"), viewModel.delta(health, markers, incremental));
		if (error != null)
			out.name("error").string(error);
		return out.endObject().toString();
	}

	/** Writes the stream since the last push; advances the cursors. */
	function writeTimelineDelta(out:JsonWriter, current:ProfilerSession):Void {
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
		writeTimeline(out, restart, timelineGap,
			newSamples.length == 0 ? emittedTimelineSequence : newSamples[0].sequence, newSamples, newStacks,
			downsampleGc(newGcStats, 128), newAllocations);
	}

	function writeTimeline(out:JsonWriter, reset:Bool, gap:Bool, fromSequence:Int, samples:Array<ProfileTimelineSample>,
			stacks:Array<ProfileStack>, counters:Array<ProfileGcStats>,
			allocations:Array<ProfileAllocationSample>):Void {
		out.beginObject().name("epoch").int(timelineEpoch).name("reset").bool(reset).name("gap").bool(gap)
			.name("fromSequence").int(fromSequence).name("toSequence").int(emittedTimelineSequence);
		ProfilerWire.writeList(out.name("samples"), samples, ProfilerWire.writeTimelineSample);
		ProfilerWire.writeList(out.name("stacks"), stacks, ProfilerWire.writeStack);
		ProfilerWire.writeList(out.name("counters"), counters, ProfilerWire.writeGcStats);
		ProfilerWire.writeList(out.name("allocations"), allocations, ProfilerWire.writeAllocation);
		out.endObject();
	}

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

	static function downsampleGc(values:Array<ProfileGcStats>, limit:Int):Array<ProfileGcStats> {
		if (values.length <= limit)
			return values;
		var step = (values.length - 1) / (limit - 1);
		return [for (index in 0...limit) values[Math.round(index * step)]];
	}
}

package profiler;

import compiler.core.InternalError;
import profiler.DiagnosticsCodec.DiagnosticsClock;
import profiler.DiagnosticsCodec.DiagnosticsFrames;
import profiler.DiagnosticsCodec.DiagnosticsReader;
import profiler.DiagnosticsTypes.DiagnosticsFrame;
import profiler.DiagnosticsTypes.DiagnosticsMetadata;
import profiler.DiagnosticsTypes.DiagnosticsRecord;
import profiler.DiagnosticsTypes.DiagnosticsSourceLine;
import profiler.DiagnosticsTypes.DiagnosticsSymbol;
import runtime.NumberText;
import std.Int64;
import std.bytes.Bytes;
import std.text.StringBuilder;
import std.time.Clock;

enum abstract ProfilerSessionState(String) from String to String {
	var Connected = "connected";
	var Running = "running";
	var Paused = "paused";
	var Failed = "failed";
	var Closed = "closed";
}

class ProfileAggregate {
	public final key:String;
	public final stableKey:String;
	public final name:String;
	public final file:Null<String>;
	public final line:Null<Int>;
	public var selfSamples = 0;
	public var totalSamples = 0;

	/** Instrumented calls (functions only; lines have none). */
	public var calls = 0;

	public function new(key:String, stableKey:String, name:String, ?file:String, ?line:Int) {
		this.key = key;
		this.stableKey = stableKey;
		this.name = name;
		this.file = file;
		this.line = line;
	}
}

class ProfileStack {
	public final key:String;
	public final frames:Array<String>;
	public final frameDetails:Array<ProfileStackFrame>;
	public var samples = 0;
	public final threadSamples = new Map<Int, Int>();

	/** The timeline sequence of the stack's latest sample, so readers can find the stacks a span of samples changed. */
	public var lastSequence = 0;

	public function new(key:String, frameDetails:Array<ProfileStackFrame>) {
		this.key = key;
		this.frameDetails = frameDetails;
		frames = [for (frame in frameDetails) frame.name];
	}
}

class ProfileStackFrame {
	public final key:String;
	public final stableKey:String;
	public final name:String;
	public final revision:Int;
	public final file:Null<String>;
	public final line:Null<Int>;
	public final nativeModule:Null<String>;
	public final nativeOffset:Null<String>;

	public function new(key:String, stableKey:String, name:String, revision:Int, ?file:String, ?line:Int,
			?nativeModule:String, ?nativeOffset:String) {
		this.key = key;
		this.stableKey = stableKey;
		this.name = name;
		this.revision = revision;
		this.file = file;
		this.line = line;
		this.nativeModule = nativeModule;
		this.nativeOffset = nativeOffset;
	}
}

class ProfileEvent {
	public final timestamp:Float;
	public final threadId:Int;
	public final eventId:Int;
	public final payload:Bytes;

	public function new(timestamp:Float, threadId:Int, eventId:Int, payload:Bytes) {
		this.timestamp = timestamp;
		this.threadId = threadId;
		this.eventId = eventId;
		this.payload = payload;
	}
}

class ProfileMetadataChange {
	public final timestamp:Float;
	public final moduleId:String;
	public final oldRevision:Int;
	public final newRevision:Int;

	public function new(timestamp:Float, moduleId:String, oldRevision:Int, newRevision:Int) {
		this.timestamp = timestamp;
		this.moduleId = moduleId;
		this.oldRevision = oldRevision;
		this.newRevision = newRevision;
	}
}

class ProfileGcStats {
	public final timestamp:Float;
	public final allocated:String;
	public final allocations:String;
	public final heap:String;
	public final collections:String;
	public final markMicros:String;

	public function new(timestamp:Float, allocated:Int64, allocations:Int64, heap:Int64, collections:Int64,
			markMicros:Int64) {
		this.timestamp = timestamp;
		this.allocated = Int64.toStr(allocated);
		this.allocations = Int64.toStr(allocations);
		this.heap = Int64.toStr(heap);
		this.collections = Int64.toStr(collections);
		this.markMicros = Int64.toStr(markMicros);
	}
}

class ProfileLeaf {
	public final timestamp:Float;
	public final threadId:Int;
	public final address:Int64;
	public final offset:Null<Int>;
	public final functionName:Null<String>;
	public final opcodeIndex:Null<Int>;
	public final opcode:Null<Int>;
	public final file:Null<String>;
	public final line:Null<Int>;

	public function new(timestamp:Float, threadId:Int, address:Int64, ?offset:Int, ?functionName:String,
			?opcodeIndex:Int, ?opcode:Int, ?file:String,
			?line:Int) {
		this.timestamp = timestamp;
		this.threadId = threadId;
		this.address = address;
		this.offset = offset;
		this.functionName = functionName;
		this.opcodeIndex = opcodeIndex;
		this.opcode = opcode;
		this.file = file;
		this.line = line;
	}
}

class ProfileTimelineSample {
	public final sequence:Int;
	public final timestamp:Float;
	public final threadId:Int;
	public final stackKey:String;

	public function new(sequence:Int, timestamp:Float, threadId:Int, stackKey:String) {
		this.sequence = sequence;
		this.timestamp = timestamp;
		this.threadId = threadId;
		this.stackKey = stackKey;
	}
}

class ProfileAllocationSample {
	public final sequence:Int;
	public final timestamp:Float;
	public final threadId:Int;
	public final requested:String;
	public final allocated:String;
	public final interval:Int;
	public final typeKind:Int;
	public final frameDetails:Array<ProfileStackFrame>;

	public function new(sequence:Int, timestamp:Float, threadId:Int, requested:Int64, allocated:Int64, interval:Int,
			typeKind:Int,
			frameDetails:Array<ProfileStackFrame>) {
		this.sequence = sequence;
		this.timestamp = timestamp;
		this.threadId = threadId;
		this.requested = Int64.toStr(requested);
		this.allocated = Int64.toStr(allocated);
		this.interval = interval;
		this.typeKind = typeKind;
		this.frameDetails = frameDetails;
	}
}

class ProfilerSnapshot {
	public final state:ProfilerSessionState;
	public final samples:Int;
	public final instrumentedCalls:Int;
	public final unresolvedFrames:Int;
	public final functions:Array<ProfileAggregate>;
	public final lines:Array<ProfileAggregate>;
	public final stacks:Array<ProfileStack>;
	public final events:Array<ProfileEvent>;
	public final leaves:Array<ProfileLeaf>;
	public final metadataChanges:Array<ProfileMetadataChange>;
	public final metadataSchema:Int;
	public final metadataRevisions:Map<String, Int>;
	public final bufferCapacity:Int64;
	public final bufferUsed:Int64;
	public final bufferUtilization:Float;
	public final requestedSampleRate:Int;
	public final metadataRefreshMs:Float;
	public final sampleRecords:Int64;
	public final generatedBytes:Int64;
	public final sentBytes:Int64;
	public final stalls:Int64;
	public final malformedSegments:Int;
	public final gcSamples:Int;
	public final threads:Map<Int, String>;
	public final gcStats:Array<ProfileGcStats>;
	public final timelineSamples:Array<ProfileTimelineSample>;
	public final allocationSamples:Array<ProfileAllocationSample>;
	public final nativeSymbolCount:Int;
	public final lastError:Null<String>;

	public function new(session:ProfilerSession) {
		state = session.state;
		samples = session.samples;
		instrumentedCalls = session.instrumentedCalls;
		unresolvedFrames = session.unresolvedFrames;
		functions = session.functionAggregates();
		lines = session.lineAggregates();
		stacks = session.stackAggregates();
		events = session.events.toArray();
		leaves = session.leaves.toArray();
		metadataChanges = session.metadataChanges.copy();
		metadataSchema = session.metadata == null ? 0 : session.metadata.schema;
		metadataRevisions = session.metadata == null ? new Map() : session.metadata.revisions.copy();
		bufferCapacity = session.bufferCapacity;
		bufferUsed = session.bufferUsed;
		bufferUtilization = session.bufferUtilization;
		requestedSampleRate = session.requestedSampleRate;
		metadataRefreshMs = session.metadataRefreshMs;
		sampleRecords = session.sampleRecords;
		generatedBytes = session.generatedBytes;
		sentBytes = session.sentBytes;
		stalls = session.stalls;
		malformedSegments = session.malformedSegments;
		gcSamples = session.gcSamples;
		threads = session.threads.copy();
		gcStats = session.gcStats.toArray();
		timelineSamples = session.timelineSamples.toArray();
		allocationSamples = session.allocationSamples.toArray();
		nativeSymbolCount = session.nativeSymbolCount();
		lastError = session.lastError;
	}
}

private class NativeSymbol {
	public final name:String;
	public final module:String;
	public final base:Int64;

	/** The frame key, built once. */
	public final key:String;

	public function new(name:String, module:String, base:Int64) {
		this.name = name;
		this.module = module;
		this.base = base;
		key = 'native:$module:$name';
	}
}

/** Owns profiler lifecycle, incremental decoding, symbolization and aggregation. */
class ProfilerSession {
	public static inline final EVENT_MODULE_REVISION = 0x484C0001;
	public static inline final EVENT_THREAD_NAME = 0x484C0002;
	public static inline final EVENT_GC_STATS = 0x484C0003;
	public static inline final EVENT_NATIVE_SYMBOL = 0x484C0004;
	public static inline final EVENT_ALLOCATION_SAMPLE = 0x484C0005;
	public static inline final EVENT_MODULE_LOADED = 0x484C0007;

	public var state(default, null):ProfilerSessionState = Connected;
	public var samples(default, null) = 0;
	public var instrumentedCalls(default, null) = 0;
	public var unresolvedFrames(default, null) = 0;
	public var bufferCapacity(default, null):Int64 = Int64.ofInt(0);
	public var bufferUsed(default, null):Int64 = Int64.ofInt(0);
	public var bufferUtilization(default, null):Float = 0;
	public var requestedSampleRate(default, null) = 0;
	public var metadataRefreshMs(default, null):Float = 0;
	public var sampleRecords(default, null):Int64 = Int64.ofInt(0);
	public var generatedBytes(default, null):Int64 = Int64.ofInt(0);
	public var sentBytes(default, null):Int64 = Int64.ofInt(0);
	public var stalls(default, null):Int64 = Int64.ofInt(0);
	public var malformedSegments(default, null) = 0;
	public var sources(default, null) = 0;
	public var gcSamples(default, null) = 0;
	public final threads = new Map<Int, String>();
	public final gcStats = new RingBuffer<ProfileGcStats>(256);
	public final timelineSamples = new RingBuffer<ProfileTimelineSample>(50000);
	public final allocationSamples = new RingBuffer<ProfileAllocationSample>(10000);
	public var timelineCapacity(get, set):Int;
	public var allocationCapacity(get, set):Int;

	/** The sequence of the latest timeline sample, counted even when the timeline keeps none. */
	public var timelineSequence(default, null) = 0;

	/** The sequence of the latest allocation sample. */
	public var allocationSequence(default, null) = 0;

	static inline final CHUNK_BYTES = 256 * 1024;

	/** The most records held for a patch's metadata; past it they are resolved with the metadata there is. */
	static inline final HELD_RECORD_LIMIT = 100000;
	/** How long a sample with an unknown frame waits for in-flight metadata or native symbols from another thread. */
	static inline final UNRESOLVED_HOLD_SECONDS = 2.0;
	static inline final UNRESOLVED_HOLD_LIMIT = 4096;
	static inline final UNKNOWN_NATIVE = "[native/unknown]";

	final nativeSymbols = new Map<String, NativeSymbol>();

	public var metadata(default, null):Null<DiagnosticsMetadata>;
	public var lastError(default, null):Null<String>;
	public final events = new RingBuffer<ProfileEvent>(256);
	public final leaves = new RingBuffer<ProfileLeaf>(256);
	public final metadataChanges:Array<ProfileMetadataChange> = [];
	public var leafCapacity(get, set):Int;
	public var eventCapacity(get, set):Int;

	final client:DiagnosticsClient;
	var capture:Null<CaptureFile>;
	var capturePath:Null<String>;
	var clock = new DiagnosticsClock();
	final functions = new Map<String, ProfileAggregate>();
	final lines = new Map<String, ProfileAggregate>();
	final stacks = new Map<String, ProfileStack>();
	// Aggregates by the metadata objects that resolved them, so a sample builds no key strings; cleared when the
	// metadata or the aggregates change.
	final functionsBySymbol = new Map<DiagnosticsSymbol, ProfileAggregate>();
	final linesBySource = new Map<DiagnosticsSourceLine, ProfileAggregate>();
	var sampleRate = 1000;
	var metadataReceived = false;
	var endSeen = false;
	var latestTime = 0.0;
	// The runtime pushes a patch's metadata after draining the buffers, so a drain that a slow reader holds up sends samples of
	// the new code first. From the patch's revision event to that metadata, records wait here.
	var awaitingMetadata = false;
	final heldRecords:Array<DiagnosticsRecord> = [];
	// Samples whose frames are not yet in `metadata` or `nativeSymbols` wait briefly here: `hl.sampler` writes to its own
	// per-thread buffer, which `hl_prof_drain` may push ahead of the main thread's EVENT_MODULE_REVISION / EVENT_MODULE_LOADED
	// and PUSH_METADATA after a live reload.
	final unresolvedPending:Array<{record:DiagnosticsRecord, queuedAt:Float}> = [];
	var flushingPending = false;
	// The frames that describe a session, kept so a capture begun mid-session can start with them.
	var sessionFrame:Null<DiagnosticsFrame>;
	var clockFrame:Null<DiagnosticsFrame>;
	var threadsFrame:Null<DiagnosticsFrame>;

	public function new(client:DiagnosticsClient)
		this.client = client;

	function get_timelineCapacity():Int
		return timelineSamples.capacity;

	function set_timelineCapacity(value:Int):Int {
		timelineSamples.resize(value);
		return value;
	}

	function get_allocationCapacity():Int
		return allocationSamples.capacity;

	function set_allocationCapacity(value:Int):Int {
		allocationSamples.resize(value);
		return value;
	}

	function get_leafCapacity():Int
		return leaves.capacity;

	function set_leafCapacity(value:Int):Int {
		leaves.resize(value);
		return value;
	}

	function get_eventCapacity():Int
		return events.capacity;

	function set_eventCapacity(value:Int):Int {
		events.resize(value);
		return value;
	}

	/**
		Starts a session and waits for the metadata it pushes first. `sources` defaults to sampling, plus allocation
		sampling when `allocationInterval` is set.
	 **/
	public function start(sampleRate:Int = 1000, allocationInterval:Int = 0, ?sources:Int):Void {
		if (state == Closed)
			throw new InternalError("Profiler session is closed");
		if (state == Running)
			pause();
		this.sampleRate = sampleRate;
		this.sources = sources != null
			? sources : DiagnosticsClient.SOURCE_SAMPLING
			| (allocationInterval > 0 ? DiagnosticsClient.SOURCE_ALLOC : 0);
		requestedSampleRate = sampleRate;
		// Ticks restart with each session; its timestamps continue from where the last one stopped.
		clock = new DiagnosticsClock();
		clock.offsetSeconds = latestTime;
		metadataReceived = false;
		endSeen = false;
		awaitingMetadata = false;
		heldRecords.truncate(0);
		unresolvedPending.truncate(0);
		flushingPending = false;
		var started = false;
		try {
			if (capturePath != null && capture == null)
				capture = new CaptureFile(capturePath, client.hello.processId, sampleRate, this.sources);
			updateStatus(client.start(this.sources, sampleRate, allocationInterval));
			started = true;
			state = Running;
			lastError = null;
			var deadline = Clock.unixTime() + 10.0;
			while (!metadataReceived) {
				var frame = client.nextFrame(0.1);
				if (frame != null)
					handle(frame);
				if (endSeen)
					throw new InternalError("The runtime ended the profiling session before it started");
				if (Clock.unixTime() > deadline)
					throw new InternalError("The runtime did not push symbol metadata");
			}
		} catch (error:Exception) {
			lastError = '$error';
			state = Failed;
			// The runtime's session is stopped, and the capture file closed incomplete; the capture stays requested, so the
			// next start records it again. Neither hides the error.
			try {
				if (started)
					client.stop();
			} catch (_:Exception) {}
			try {
				if (capture != null)
					capture.close(false);
			} catch (_:Exception) {}
			capture = null;
			throw error;
		}
	}

	/** Stops the session and consumes everything it recorded. */
	public function pause():Void {
		if (state != Running)
			return;
		try {
			updateStatus(client.stop());
			drainQueued();
		} catch (error:Exception) {
			lastError = '$error';
			state = Failed;
			throw error;
		}
		state = Paused;
	}

	/**
		Consumes the frames the runtime has pushed, waiting up to `waitSeconds` for the first. Returns after about
		`maxBytes` of frames. Throws if the connection fails or the runtime ends the session.
	 **/
	public function poll(maxBytes:Int = 1024 * 1024, waitSeconds:Float = 0.0):Int {
		if (state != Running)
			return 0;
		try {
			var records = 0, bytes = 0, frame = client.nextFrame(waitSeconds);
			while (frame != null) {
				bytes += frame.payload.length;
				records += handle(frame);
				if (bytes >= maxBytes || endSeen)
					break;
				frame = client.nextFrame(0.0);
			}
			if (endSeen)
				throw new InternalError("The runtime ended the profiling session");
			if (unresolvedPending.length > 0)
				retryUnresolvedPending(false);
			lastError = null;
			return records;
		} catch (error:Exception) {
			lastError = '$error';
			state = Failed;
			throw error;
		}
	}

	public function snapshot():ProfilerSnapshot
		return new ProfilerSnapshot(this);

	public function reset():Void {
		samples = 0;
		instrumentedCalls = 0;
		unresolvedFrames = 0;
		functions.clear();
		lines.clear();
		stacks.clear();
		functionsBySymbol.clear();
		linesBySource.clear();
		events.clear();
		leaves.clear();
		metadataChanges.truncate(0);
		gcStats.clear();
		timelineSamples.clear();
		allocationSamples.clear();
		timelineSequence = 0;
		allocationSequence = 0;
		nativeSymbols.clear();
		gcSamples = 0;
		awaitingMetadata = false;
		heldRecords.truncate(0);
		unresolvedPending.truncate(0);
		flushingPending = false;
	}

	public function close():Void {
		if (state == Closed)
			return;
		try
			pause()
		catch (_:Exception) {}
		stopCapture();
		client.close();
		state = Closed;
	}

	/**
		Records the session's pushed frames to an HLPC v2 capture. Before `start` the capture begins with the next
		session; while one runs it begins with the frames that describe it. A capture ends with its session.
	 **/
	public function startCapture(path:String):Void {
		if (capturePath != null)
			throw new InternalError("Profiler capture is already active");
		capturePath = path;
		if (state != Running)
			return;
		var activeCapture = new CaptureFile(path, client.hello.processId, sampleRate, sources);
		try {
			if (sessionFrame != null)
				activeCapture.frame(sessionFrame);
			activeCapture.metadata(client.metadataBytes());
			if (clockFrame != null)
				activeCapture.frame(clockFrame);
			if (threadsFrame != null)
				activeCapture.frame(threadsFrame);
			capture = activeCapture;
		} catch (error:Exception) {
			try activeCapture.close(false) catch (_:Exception) {}
			capture = null;
			capturePath = null;
			throw error;
		}
	}

	/** Closes the capture. It is complete only if its session ended while it was recording. */
	public function stopCapture():Void {
		if (capture != null)
			capture.close(false);
		capture = null;
		capturePath = null;
	}

	public function captureActive():Bool
		return capturePath != null;

	public function nativeSymbolCount():Int {
		var count = 0;
		for (_ in nativeSymbols)
			count++;
		return count;
	}

	function drainQueued():Void {
		var frame = client.nextFrame(0.0);
		while (frame != null) {
			handle(frame);
			frame = client.nextFrame(0.0);
		}
		// A paused session shows everything it was sent.
		consumeHeldRecords();
		retryUnresolvedPending(true);
	}

	function updateStatus(status:profiler.DiagnosticsTypes.DiagnosticsStatus):Void
		updateBuffers(status.chunks, status.chunksInUse);

	function updateBuffers(chunks:Int, chunksInUse:Int):Void {
		bufferCapacity = Int64.mul(Int64.ofInt(chunks), Int64.ofInt(CHUNK_BYTES));
		bufferUsed = Int64.mul(Int64.ofInt(chunksInUse), Int64.ofInt(CHUNK_BYTES));
		bufferUtilization = chunks == 0 ? 0 : chunksInUse / chunks;
	}

	/** Applies one pushed frame and returns the records it held. */
	function handle(frame:DiagnosticsFrame):Int {
		var activeCapture = capture;
		if (activeCapture != null) {
			activeCapture.frame(frame);
			if (frame.type == DiagnosticsFrames.PUSH_END) {
				activeCapture.close(true);
				capture = null;
				capturePath = null;
			}
		}
		switch frame.type {
			case DiagnosticsFrames.PUSH_METADATA:
				applyMetadata(frame.payload);
			case DiagnosticsFrames.PUSH_SESSION:
				var info = DiagnosticsFrames.session(frame.payload);
				clock.nominalHz = NumberText.parseFloat(Int64.toStr(info.nominalHz));
				sessionFrame = frame;
			case DiagnosticsFrames.PUSH_CLOCK:
				clock.add(DiagnosticsFrames.clock(frame.payload));
				clockFrame = frame;
			case DiagnosticsFrames.PUSH_THREADS:
				for (thread in DiagnosticsFrames.threads(frame.payload))
					threads.set(thread.id, thread.name);
				threadsFrame = frame;
			case DiagnosticsFrames.PUSH_STATS:
				var stats = DiagnosticsFrames.stats(frame.payload);
				updateBuffers(stats.chunkCount, stats.chunksInUse);
				stalls = stats.stalls;
				sentBytes = stats.sentBytes;
			case DiagnosticsFrames.PUSH_END:
				consumeHeldRecords();
				retryUnresolvedPending(true);
				endSeen = true;
			case DiagnosticsFrames.PUSH_DATA:
				return handleData(frame);
			default:
		}
		return 0;
	}

	function handleData(frame:DiagnosticsFrame):Int {
		var records;
		try {
			var data = DiagnosticsFrames.data(frame.payload);
			records = DiagnosticsFrames.records(clock, data.threadId, data.records);
			generatedBytes = Int64.add(generatedBytes, Int64.ofInt(data.rawLength));
		} catch (_:Exception) {
			malformedSegments++;
			return 0;
		}
		for (record in records)
			consumeInOrder(record);
		return records.length;
	}

	function consumeInOrder(record:DiagnosticsRecord):Void {
		if (!awaitingMetadata) {
			consume(record);
			return;
		}
		heldRecords.push(record);
		if (heldRecords.length >= HELD_RECORD_LIMIT)
			consumeHeldRecords();
	}

	/** Resolves the records that waited for metadata, in order; a later patch's revision event among them holds the rest. */
	function consumeHeldRecords():Void {
		awaitingMetadata = false;
		var records = heldRecords.copy();
		heldRecords.truncate(0);
		for (record in records)
			consumeInOrder(record);
	}

	function applyMetadata(payload:Bytes):Void {
		var previous = metadata,
			started = Clock.unixTime(),
			next = profiler.DiagnosticsCodec.metadata(payload);
		metadataRefreshMs = (Clock.unixTime() - started) * 1000;
		if (previous != null)
			for (moduleId => revision in next.revisions) {
				var oldRevision = previous.revisions.get(moduleId);
				if (oldRevision != null && oldRevision != revision)
					metadataChanges.push(new ProfileMetadataChange(latestTime, moduleId, oldRevision, revision));
			}
		metadata = next;
		functionsBySymbol.clear();
		linesBySource.clear();
		metadataReceived = true;
		// Re-resolve any samples that arrived ahead of this metadata (e.g. sampler thread drained before the reload event).
		retryUnresolvedPending(false);
		// Metadata is built when it is sent, so any that follows a revision event describes that patch.
		consumeHeldRecords();
	}

	function hasUnresolvedFrame(frames:Array<Int64>):Bool {
		for (address in frames)
			if (resolve(address) == null && !nativeSymbols.exists(Int64.toStr(address)))
				return true;
		return false;
	}

	function retryUnresolvedPending(forceAll:Bool):Void {
		if (unresolvedPending.length == 0 || flushingPending)
			return;
		var now = forceAll ? 0.0 : Clock.unixTime(),
			pending = unresolvedPending.copy();
		unresolvedPending.truncate(0);
		var previous = flushingPending;
		flushingPending = true;
		try {
			for (entry in pending) {
				if (forceAll || !hasUnresolvedFrame(entry.record.frames)
					|| now - entry.queuedAt >= UNRESOLVED_HOLD_SECONDS)
					consume(entry.record);
				else
					unresolvedPending.push(entry);
			}
		} catch (error:Exception) {
			flushingPending = previous;
			throw error;
		}
		flushingPending = previous;
	}

	public function functionAggregates():Array<ProfileAggregate>
		return sorted(functions);

	public function lineAggregates():Array<ProfileAggregate>
		return sorted(lines);

	public function stack(key:String):Null<ProfileStack>
		return stacks.get(key);

	/** The stacks sampled after timeline sequence `sequence`, unsorted. */
	public function stacksSince(sequence:Int):Array<ProfileStack>
		return [for (value in stacks) if (value.lastSequence > sequence) value];

	public function stackAggregates():Array<ProfileStack> {
		var result = [for (value in stacks) value];
		result.sort((left, right) -> right.samples - left.samples);
		return result;
	}

	function consume(record:DiagnosticsRecord):Void {
		if (record.timestamp > latestTime)
			latestTime = record.timestamp;
		if (record.kind == DiagnosticsFrames.KIND_ENTER) {
			instrumentedCalls++;
			var symbol = resolve(record.frames[0]);
			if (symbol != null)
				functionAggregate(symbol).calls++;
			return;
		}
		if (record.kind == DiagnosticsFrames.KIND_EVENT) {
			consumeEvent(record);
			return;
		}
		var frames = record.frames;
		if (!flushingPending && frames.length > 0 && hasUnresolvedFrame(frames)) {
			unresolvedPending.push({record: record, queuedAt: Clock.unixTime()});
			if (unresolvedPending.length > UNRESOLVED_HOLD_LIMIT) {
				var oldest = unresolvedPending.shift();
				if (oldest != null) {
					flushingPending = true;
					try
						consume(oldest.record)
					catch (error:Exception) {
						flushingPending = false;
						throw error;
					}
					flushingPending = false;
				}
			}
			return;
		}
		samples++;
		sampleRecords = Int64.add(sampleRecords, Int64.ofInt(1));
		if (record.flags & 1 != 0)
			gcSamples++;
		if (!threads.exists(record.threadId))
			threads.set(record.threadId, 'Thread ${record.threadId}');
		if (frames.length == 0)
			return;
		// Each frame is resolved once; the leaf, the aggregates and the stack all read these.
		var symbols:Array<Null<DiagnosticsSymbol>> = [],
			locations:Array<Null<DiagnosticsSourceLine>> = [],
			natives:Array<Null<NativeSymbol>> = [];
		for (address in frames) {
			var symbol = resolve(address),
				native = symbol == null ? nativeSymbols.get(Int64.toStr(address)) : null;
			if (symbol == null && native == null)
				unresolvedFrames++;
			symbols.push(symbol);
			locations.push(symbol == null ? null : symbol.sourceAt(address));
			natives.push(native);
		}
		captureLeaf(record, symbols[0], locations[0]);
		// Self samples go to the innermost resolved frame.
		var innermost = true;
		for (index in 0...frames.length) {
			var symbol = symbols[index];
			if (symbol == null)
				continue;
			var aggregate = functionAggregate(symbol);
			aggregate.totalSamples++;
			if (innermost)
				aggregate.selfSamples++;
			var location = locations[index];
			if (location != null) {
				var line = lineAggregate(symbol, location);
				line.totalSamples++;
				if (innermost)
					line.selfSamples++;
			}
			innermost = false;
		}
		// Stacks run root first.
		var keyBuffer = new StringBuilder();
		for (index in 0...frames.length) {
			var position = frames.length - index - 1,
				symbol = symbols[position],
				native = natives[position];
			if (index != 0)
				keyBuffer.append(";");
			keyBuffer.append(symbol != null ? functionAggregate(symbol).key : native != null
				? native.key : UNKNOWN_NATIVE);
		}
		var key = keyBuffer.toString(),
			stack = stacks.get(key);
		if (stack == null) {
			stack = new ProfileStack(key, [for (index in 0...frames.length) {
				var position = frames.length - index - 1;
				frameDetail(frames[position], symbols[position], locations[position], natives[position]);
			}]);
			stacks.set(key, stack);
		}
		stack.samples++;
		var threadSamples = stack.threadSamples.get(record.threadId);
		stack.threadSamples.set(record.threadId, (threadSamples == null ? 0 : threadSamples) + 1);
		stack.lastSequence = ++timelineSequence;
		timelineSamples.push(new ProfileTimelineSample(timelineSequence, record.timestamp, record.threadId, key));
	}

	function consumeEvent(record:DiagnosticsRecord):Void {
		events.push(new ProfileEvent(record.timestamp, record.threadId, record.value, record.payload));
		// The runtime pushes the metadata for a new module revision, so EVENT_MODULE_REVISION asks for none, but what follows it
		// may run code that only that metadata resolves.
		if (record.value == EVENT_MODULE_REVISION && record.payload.length == 12) {
			var input = new DiagnosticsReader(record.payload),
				moduleId = Int64.toStr(input.u64()),
				revision = input.u32(),
				known = metadata == null ? null : metadata.revisions.get(moduleId);
			if (known == null || known < revision)
				awaitingMetadata = true;
		}
		if (record.value == EVENT_MODULE_LOADED && record.payload.length == 8) {
			var input = new DiagnosticsReader(record.payload),
				moduleId = Int64.toStr(input.u64());
			if (metadata == null || !metadata.revisions.exists(moduleId))
				awaitingMetadata = true;
		}
		if (record.value == EVENT_THREAD_NAME)
			threads.set(record.threadId, record.payload.toString());
		if (record.value == EVENT_GC_STATS && record.payload.length == 40) {
			var input = new DiagnosticsReader(record.payload);
			gcStats.push(new ProfileGcStats(record.timestamp, input.u64(), input.u64(), input.u64(), input.u64(),
				input.u64()));
		}
		if (record.value == EVENT_NATIVE_SYMBOL && record.payload.length >= 24) {
			var input = new DiagnosticsReader(record.payload),
				pc = Int64.toStr(input.u64()),
				base = input.u64();
			var moduleLength = input.u32(), symbolLength = input.u32();
			// Lengths are unsigned on the wire: one past 2^31 reads negative here.
			if (moduleLength >= 0
				&& symbolLength >= 0
				&& moduleLength <= input.remaining()
				&& symbolLength == input.remaining() - moduleLength) {
				var module = input.take(moduleLength).toString(),
					name = input.take(symbolLength).toString();
				nativeSymbols.set(pc, new NativeSymbol(name, module, base));
				if (unresolvedPending.length > 0)
					retryUnresolvedPending(false);
			}
		}
		if (record.value == EVENT_ALLOCATION_SAMPLE && record.payload.length >= 32
			&& (record.payload.length - 32) % 8 == 0) {
			var input = new DiagnosticsReader(record.payload),
				requested = input.u64(),
				allocated = input.u64(),
				interval = input.u32(),
				typeKind = input.u32(),
				count = input.u32();
			input.u32();
			if (count == (input.remaining() / 8).toInt()) {
				var frames = [for (_ in 0...count) input.u64()];
				allocationSamples.push(new ProfileAllocationSample(++allocationSequence, record.timestamp,
					record.threadId, requested, allocated,
					interval, typeKind, resolveFrames(frames)));
			}
		}
	}

	/** The frames root first, each resolved once. */
	function resolveFrames(frames:Array<Int64>):Array<ProfileStackFrame> {
		return [for (index in 0...frames.length) {
			var address = frames[frames.length - index - 1],
				symbol = resolve(address);
			symbol == null ? frameDetail(address, null, null,
				nativeSymbols.get(Int64.toStr(address))) : frameDetail(address,
				symbol, symbol.sourceAt(address), null);
		}];
	}

	function frameDetail(address:Int64, symbol:Null<DiagnosticsSymbol>, location:Null<DiagnosticsSourceLine>,
			native:Null<NativeSymbol>):ProfileStackFrame {
		if (symbol != null) {
			var aggregate = functionAggregate(symbol);
			return new ProfileStackFrame(aggregate.key, aggregate.stableKey, symbol.name, symbol.revision,
				location == null ? null : location.file, location == null ? null : location.line);
		}
		if (native == null)
			return new ProfileStackFrame(UNKNOWN_NATIVE, UNKNOWN_NATIVE, UNKNOWN_NATIVE, 0);
		return new ProfileStackFrame(native.key, native.key, native.name, 0, null, null, native.module,
			Int64.toStr(Int64.sub(address, native.base)));
	}

	function captureLeaf(record:DiagnosticsRecord, symbol:Null<DiagnosticsSymbol>,
			location:Null<DiagnosticsSourceLine>):Void {
		var address = record.frames[0];
		if (symbol == null) {
			leaves.push(new ProfileLeaf(record.timestamp, record.threadId, address));
			return;
		}
		var relative = Int64.sub(address, symbol.start),
			offset:Null<Int> = relative.high == 0 ? relative.low : null;
		leaves.push(location == null ? new ProfileLeaf(record.timestamp, record.threadId, address, offset,
			symbol.name) : new ProfileLeaf(record.timestamp, record.threadId, address, offset, symbol.name,
			location.opcodeIndex, location.opcode, location.file, location.line));
	}

	function resolve(address:Int64):Null<DiagnosticsSymbol> {
		if (metadata == null)
			return null;
		var values = metadata.symbols, low = 0, high = values.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (Int64.ucompare(values[middle].start, address) <= 0)
				low = middle + 1;
			else
				high = middle;
		}
		return low != 0 && Int64.ucompare(address, values[low - 1].end) < 0 ? values[low - 1] : null;
	}

	function functionAggregate(symbol:DiagnosticsSymbol):ProfileAggregate {
		var cached = functionsBySymbol.get(symbol);
		if (cached != null)
			return cached;
		var key = '${symbol.moduleId}:${symbol.revision}:${symbol.functionId}',
			value = functions.get(key);
		if (value == null) {
			value = new ProfileAggregate(key, '${symbol.moduleId}:${symbol.functionId}', symbol.name);
			functions.set(key, value);
		}
		functionsBySymbol.set(symbol, value);
		return value;
	}

	function lineAggregate(symbol:DiagnosticsSymbol, source:DiagnosticsSourceLine):ProfileAggregate {
		var cached = linesBySource.get(source);
		if (cached != null)
			return cached;
		var key = '${symbol.moduleId}:${symbol.revision}:${symbol.functionId}:${source.file}:${source.line}',
			value = lines.get(key);
		if (value == null) {
			value = new ProfileAggregate(key, '${symbol.moduleId}:${symbol.functionId}:${source.file}:${source.line}',
				symbol.name, source.file, source.line);
			lines.set(key, value);
		}
		linesBySource.set(source, value);
		return value;
	}

	static function sorted(values:Map<String, ProfileAggregate>):Array<ProfileAggregate> {
		var result = [for (value in values) value];
		result.sort((left, right) -> left.selfSamples != right.selfSamples ? right.selfSamples
			- left.selfSamples : left.totalSamples != right.totalSamples ? right.totalSamples
			- left.totalSamples : right.calls
			- left.calls);
		return result;
	}
}

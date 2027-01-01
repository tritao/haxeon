package profiler;

import profiler.ProfilerSession.ProfileAggregate;
import profiler.ProfilerSession.ProfileAllocationSample;
import profiler.ProfilerSession.ProfileEvent;
import profiler.ProfilerSession.ProfileGcStats;
import profiler.ProfilerSession.ProfileLeaf;
import profiler.ProfilerSession.ProfileMetadataChange;
import profiler.ProfilerSession.ProfileStack;
import profiler.ProfilerSession.ProfileStackFrame;
import profiler.ProfilerSession.ProfileTimelineSample;
import std.Int64;
import std.json.JsonWriter;

typedef ProfilerThread = {
	var id:Int;
	var name:String;
}

typedef ProfilerThreadSamples = {
	var threadId:Int;
	var samples:Int;
}

/** The runtime's condition, as the editor's health bar shows it. */
typedef ProfilerHealth = {
	var bufferCapacity:String;
	var bufferUsed:String;
	var bufferUtilization:Float;
	var requestedSampleRate:Int;
	var metadataRefreshMs:Float;
	var stalls:String;
	var sentBytes:String;
	var malformedSegments:Int;
	var generatedBytes:String;
	var gcSamples:Int;
	var threads:Array<ProfilerThread>;
	var gcStats:Array<ProfileGcStats>;
	var nativeSymbolCount:Int;
}

/** A call-tree node: one path from a root frame. */
typedef ProfilerNodeValue = {
	var id:String;
	var parentId:Null<String>;
	var stableKey:String;
	var name:String;
	var depth:Int;
	var file:Null<String>;
	var line:Null<Int>;
	var selfSamples:Int;
	var totalSamples:Int;
	var revisions:Array<Int>;
	var threadSamples:Array<ProfilerThreadSamples>;
}

typedef ProfilerTreeValue = {
	var node:ProfilerNodeValue;
	var children:Array<ProfilerTreeValue>;
}

/** The whole call tree and flame graph. */
typedef ProfilerViewState = {
	var callTree:Array<ProfilerTreeValue>;
	var flameGraph:Array<ProfilerNodeValue>;
	var health:ProfilerHealth;
	var revisionMarkers:Array<ProfileMetadataChange>;
}

/** The view's nodes that changed. */
typedef ProfilerViewDelta = {
	var samples:Int;
	var nodes:Array<ProfilerNodeValue>;
	var health:ProfilerHealth;
	var revisionMarkers:Array<ProfileMetadataChange>;
}

/**
	The JSON of the profiler's answers and notifications. The VS Code panel reads these names (`profilerMessages.ts`), so
	they, and the order of the fields, stay as they are.
 **/
class ProfilerWire {
	public static function writeList<T>(out:JsonWriter, values:Iterable<T>, write:(JsonWriter, T) -> Void):Void {
		out.beginArray();
		for (value in values)
			write(out, value);
		out.endArray();
	}

	public static function writeThread(out:JsonWriter, thread:ProfilerThread):Void
		out.beginObject().name("id").int(thread.id).name("name").string(thread.name).endObject();

	public static function writeGcStats(out:JsonWriter, stats:ProfileGcStats):Void
		out.beginObject().name("timestamp").float(stats.timestamp).name("allocated").string(stats.allocated)
			.name("allocations").string(stats.allocations).name("heap").string(stats.heap).name("collections")
			.string(stats.collections).name("markMicros").string(stats.markMicros).endObject();

	public static function writeMetadataChange(out:JsonWriter, change:ProfileMetadataChange):Void
		out.beginObject().name("timestamp").float(change.timestamp).name("moduleId").string(change.moduleId)
			.name("oldRevision").int(change.oldRevision).name("newRevision").int(change.newRevision).endObject();

	public static function writeAggregate(out:JsonWriter, value:ProfileAggregate):Void {
		out.beginObject().name("key").string(value.key).name("stableKey").string(value.stableKey).name("name")
			.string(value.name).name("file").string(value.file);
		writeNullableInt(out.name("line"), value.line);
		out.name("selfSamples").int(value.selfSamples).name("totalSamples").int(value.totalSamples).name("calls")
			.int(value.calls).endObject();
	}

	public static function writeStack(out:JsonWriter, stack:ProfileStack):Void {
		out.beginObject().name("key").string(stack.key).name("frames").strings(stack.frames);
		writeList(out.name("frameDetails"), stack.frameDetails, writeFrame);
		out.name("threadSamples").beginArray();
		for (threadId => samples in stack.threadSamples)
			writeThreadSamples(out, {threadId: threadId, samples: samples});
		out.endArray().name("samples").int(stack.samples).endObject();
	}

	public static function writeLeaf(out:JsonWriter, leaf:ProfileLeaf):Void {
		out.beginObject().name("timestamp").float(leaf.timestamp).name("threadId").int(leaf.threadId).name("pc")
			.string(Int64.toStr(leaf.address));
		writeNullableInt(out.name("offset"), leaf.offset);
		out.name("functionName").string(leaf.functionName);
		writeNullableInt(out.name("opcodeIndex"), leaf.opcodeIndex);
		writeNullableInt(out.name("opcode"), leaf.opcode);
		out.name("file").string(leaf.file);
		writeNullableInt(out.name("line"), leaf.line);
		out.endObject();
	}

	public static function writeEvent(out:JsonWriter, event:ProfileEvent):Void
		out.beginObject().name("eventId").int(event.eventId).name("payloadHex").string(event.payload.toHex())
			.name("threadId").int(event.threadId).name("timestamp").float(event.timestamp).endObject();

	public static function writeTimelineSample(out:JsonWriter, sample:ProfileTimelineSample):Void
		out.beginObject().name("sequence").int(sample.sequence).name("stackKey").string(sample.stackKey)
			.name("threadId").int(sample.threadId).name("timestamp").float(sample.timestamp).endObject();

	public static function writeAllocation(out:JsonWriter, sample:ProfileAllocationSample):Void {
		out.beginObject().name("allocated").string(sample.allocated);
		writeList(out.name("frameDetails"), sample.frameDetails, writeFrame);
		out.name("interval").int(sample.interval).name("requested").string(sample.requested).name("sequence")
			.int(sample.sequence).name("threadId").int(sample.threadId).name("timestamp").float(sample.timestamp)
			.name("typeKind").int(sample.typeKind).endObject();
	}

	public static function writeViewState(out:JsonWriter, state:ProfilerViewState):Void {
		out.beginObject();
		writeList(out.name("callTree"), state.callTree, writeTree);
		writeList(out.name("flameGraph"), state.flameGraph, writeNode);
		writeHealth(out.name("health"), state.health);
		writeList(out.name("revisionMarkers"), state.revisionMarkers, writeMetadataChange);
		out.endObject();
	}

	public static function writeViewDelta(out:JsonWriter, delta:ProfilerViewDelta):Void {
		out.beginObject().name("samples").int(delta.samples);
		writeList(out.name("nodes"), delta.nodes, writeNode);
		writeHealth(out.name("health"), delta.health);
		writeList(out.name("revisionMarkers"), delta.revisionMarkers, writeMetadataChange);
		out.endObject();
	}

	static function writeFrame(out:JsonWriter, frame:ProfileStackFrame):Void {
		out.beginObject().name("key").string(frame.key).name("stableKey").string(frame.stableKey).name("name")
			.string(frame.name).name("revision").int(frame.revision).name("file").string(frame.file);
		writeNullableInt(out.name("line"), frame.line);
		out.name("nativeModule").string(frame.nativeModule).name("nativeOffset").string(frame.nativeOffset)
			.endObject();
	}

	static function writeThreadSamples(out:JsonWriter, thread:ProfilerThreadSamples):Void
		out.beginObject().name("samples").int(thread.samples).name("threadId").int(thread.threadId).endObject();

	static function writeNode(out:JsonWriter, node:ProfilerNodeValue):Void {
		out.beginObject().name("id").string(node.id).name("parentId").string(node.parentId).name("stableKey")
			.string(node.stableKey).name("name").string(node.name).name("depth").int(node.depth).name("file")
			.string(node.file);
		writeNullableInt(out.name("line"), node.line);
		out.name("selfSamples").int(node.selfSamples).name("totalSamples").int(node.totalSamples);
		writeList(out.name("revisions"), node.revisions, (writer, revision) -> writer.int(revision));
		writeList(out.name("threadSamples"), node.threadSamples, writeThreadSamples);
		out.endObject();
	}

	static function writeTree(out:JsonWriter, tree:ProfilerTreeValue):Void {
		writeNode(out.beginObject().name("node"), tree.node);
		writeList(out.name("children"), tree.children, writeTree);
		out.endObject();
	}

	static function writeHealth(out:JsonWriter, health:ProfilerHealth):Void {
		out.beginObject().name("bufferCapacity").string(health.bufferCapacity).name("bufferUsed")
			.string(health.bufferUsed).name("bufferUtilization").float(health.bufferUtilization)
			.name("requestedSampleRate").int(health.requestedSampleRate).name("metadataRefreshMs")
			.float(health.metadataRefreshMs).name("stalls").string(health.stalls).name("sentBytes")
			.string(health.sentBytes).name("malformedSegments").int(health.malformedSegments).name("generatedBytes")
			.string(health.generatedBytes).name("gcSamples").int(health.gcSamples);
		writeList(out.name("threads"), health.threads, writeThread);
		writeList(out.name("gcStats"), health.gcStats, writeGcStats);
		out.name("nativeSymbolCount").int(health.nativeSymbolCount).endObject();
	}

	static function writeNullableInt(out:JsonWriter, value:Null<Int>):Void {
		if (value == null)
			out.nil();
		else
			out.int(value);
	}
}

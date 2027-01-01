import profiler.ProfilerSession.ProfileMetadataChange;
import profiler.ProfilerSession.ProfileStack;
import profiler.ProfilerSession.ProfileStackFrame;
import profiler.ProfilerViewModel;
import profiler.ProfilerWire;
import profiler.ProfilerWire.ProfilerHealth;
import std.json.JsonWriter;

class ProfilerViewModelMain {
	static function require(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		var model = new ProfilerViewModel();
		var first = model.update(3, [stack("r1", 3, 1)], health(), []);
		require(first.state.flameGraph.length == 2, "expected root and leaf flame nodes");
		require(first.state.callTree.length == 1 && first.state.callTree[0].children.length == 1,
			"expected a nested call tree");
		require(first.delta.nodes.length == 2, "initial delta omitted nodes");

		var second = model.update(5, [stack("r1", 3, 1), stack("r2", 2, 2)], health(),
			[new ProfileMetadataChange(2.0, "1", 1, 2)]);
		var leaf = second.state.flameGraph[1];
		require(leaf.totalSamples == 5 && leaf.selfSamples == 5, "stable nodes did not merge cumulative revisions");
		require(leaf.revisions.length == 2 && leaf.revisions[0] == 1 && leaf.revisions[1] == 2,
			"revision detail was lost");
		require(leaf.file == "Work.hx" && leaf.line == 2, "latest revision source location was not retained");
		require(second.delta.nodes.length == 2 && second.delta.nodes[1].totalSamples == 5,
			"incremental delta was incorrect");
		require(second.state.health.requestedSampleRate == 250
			&& second.state.revisionMarkers.length == 1, "health or revision markers missing");

		var out = new JsonWriter();
		ProfilerWire.writeViewDelta(out, second.delta);
		require(out.toString() == '{"samples":5,"nodes":['
			+ '{"id":"1:10","parentId":null,"stableKey":"1:10","name":"Main.main","depth":0,"file":null,"line":null,'
			+ '"selfSamples":0,"totalSamples":5,"revisions":[1,2],"threadSamples":[]},'
			+ '{"id":"1:10>1:11","parentId":"1:10","stableKey":"1:11","name":"Work.work","depth":1,"file":"Work.hx",'
			+ '"line":2,"selfSamples":5,"totalSamples":5,"revisions":[1,2],"threadSamples":[]}],'
			+ '"health":{"bufferCapacity":"8388608","bufferUsed":"1024","bufferUtilization":0.01,'
			+ '"requestedSampleRate":250,"metadataRefreshMs":0.4,"stalls":"0","sentBytes":"0","malformedSegments":0,'
			+ '"generatedBytes":"0","gcSamples":0,"threads":[],"gcStats":[],"nativeSymbolCount":0},'
			+ '"revisionMarkers":[{"timestamp":2,"moduleId":"1","oldRevision":1,"newRevision":2}]}',
			"view delta JSON changed: " + out.toString());

		var reset = model.update(0, [], health(), []);
		require(reset.state.flameGraph.length == 0 && reset.state.callTree.length == 0,
			"sample reset retained stale nodes");
		println("PASS: profiler view model incrementally merges revisions");
	}

	static function stack(key:String, samples:Int, revision:Int):ProfileStack {
		var result = new ProfileStack(key, [
			new ProfileStackFrame('1:$revision:10', "1:10", "Main.main", revision),
			new ProfileStackFrame('1:$revision:11', "1:11", "Work.work", revision, "Work.hx", revision)
		]);
		result.samples = samples;
		return result;
	}

	static function health():ProfilerHealth
		return {
			bufferCapacity: "8388608",
			bufferUsed: "1024",
			bufferUtilization: 0.01,
			requestedSampleRate: 250,
			metadataRefreshMs: 0.4,
			stalls: "0",
			sentBytes: "0",
			malformedSegments: 0,
			generatedBytes: "0",
			gcSamples: 0,
			threads: [],
			gcStats: [],
			nativeSymbolCount: 0
		};
}

package profiler;

import compiler.core.InternalError;
import profiler.ProfilerSession.ProfileMetadataChange;
import profiler.ProfilerSession.ProfileStack;
import profiler.ProfilerWire.ProfilerHealth;
import profiler.ProfilerWire.ProfilerNodeValue;
import profiler.ProfilerWire.ProfilerTreeValue;
import profiler.ProfilerWire.ProfilerViewDelta;
import profiler.ProfilerWire.ProfilerViewState;

private class ProfilerViewNode {
	public final id:String;
	public final parentId:Null<String>;
	public final stableKey:String;
	public final name:String;
	public final depth:Int;
	public var selfSamples = 0;
	public var totalSamples = 0;
	public final revisions = new Map<Int, Bool>();
	public final children:Array<String> = [];
	public final threadSamples = new Map<Int, Int>();
	public var file:Null<String>;
	public var line:Null<Int>;
	public var locationRevision = 0;

	public function new(id:String, parentId:Null<String>, stableKey:String, name:String, depth:Int) {
		this.id = id;
		this.parentId = parentId;
		this.stableKey = stableKey;
		this.name = name;
		this.depth = depth;
	}
}

/** Incrementally turns cumulative profiler snapshots into editor call-tree and flame-graph state. */
class ProfilerViewModel {
	final nodes = new Map<String, ProfilerViewNode>();
	final roots:Array<String> = [];
	final stackSamples = new Map<String, Int>();
	final stackThreadSamples = new Map<String, Int>();
	// The nodes changed since the last delta was taken.
	final pending = new Map<String, Bool>();
	var lastSamples = 0;

	public function new() {}

	public function reset():Void {
		nodes.clear();
		roots.truncate(0);
		stackSamples.clear();
		stackThreadSamples.clear();
		pending.clear();
		lastSamples = 0;
	}

	/** Merges the cumulative totals of `stacks` and takes the delta. */
	public function update(samples:Int, stacks:Array<ProfileStack>, health:ProfilerHealth,
			revisionMarkers:Array<ProfileMetadataChange>):{
				state:ProfilerViewState,
				delta:ProfilerViewDelta
			} {
		mergeStacks(samples, stacks);
		return {state: state(health, revisionMarkers), delta: delta(health, revisionMarkers, true)};
	}

	/**
		Merges the cumulative totals of `stacks`. A stack left out is unchanged, so a caller may pass only the stacks
		sampled since it last merged. The nodes this changes stay pending until a `delta` takes them.
	 **/
	public function mergeStacks(samples:Int, stacks:Iterable<ProfileStack>):Void {
		if (samples < lastSamples)
			reset();
		lastSamples = samples;
		for (stack in stacks)
			merge(stack);
	}

	/** The whole call tree and flame graph. */
	public function state(health:ProfilerHealth, revisionMarkers:Array<ProfileMetadataChange>):ProfilerViewState {
		var callTree:Array<ProfilerTreeValue> = [];
		for (id in roots) {
			var n = nodes.get(id);
			if (n != null)
				callTree.push(treeValue(n));
		}
		return {
			callTree: callTree,
			flameGraph: sortedNodes(),
			health: health,
			revisionMarkers: revisionMarkers
		};
	}

	/** The nodes changed since the last delta was taken; `take` clears them, so the next delta starts empty. */
	public function delta(health:ProfilerHealth, revisionMarkers:Array<ProfileMetadataChange>,
			take:Bool):ProfilerViewDelta {
		var changedValues:Array<ProfilerNodeValue> = [];
		for (id in pending.keys()) {
			var n = nodes.get(id);
			if (n != null)
				changedValues.push(nodeValue(n));
		}
		changedValues.sort(compareNodes);
		if (take)
			pending.clear();
		return {
			samples: lastSamples,
			nodes: changedValues,
			health: health,
			revisionMarkers: revisionMarkers
		};
	}

	function merge(stack:ProfileStack):Void {
		var key = stack.key,
			previous = stackSamples.get(key);
		if (previous == null)
			previous = 0;
		var increment = stack.samples - previous;
		stackSamples.set(key, stack.samples);
		if (increment <= 0)
			return;
		var threadIncrements:Array<{id:Int, samples:Int}> = [];
		for (id => count in stack.threadSamples) {
			var threadKey = key + "#" + id,
				old = stackThreadSamples.get(threadKey);
			if (old == null)
				old = 0;
			stackThreadSamples.set(threadKey, count);
			if (count > old)
				threadIncrements.push({id: id, samples: count - old});
		}
		var parent:Null<String> = null,
			depth = 0,
			path = "";
		for (frame in stack.frameDetails) {
			var stableKey = frame.stableKey,
				revision = frame.revision;
			path = path == "" ? stableKey : path + ">" + stableKey;
			var node = nodes.get(path);
			if (node == null) {
				node = new ProfilerViewNode(path, parent, stableKey, frame.name, depth);
				nodes.set(path, node);
				var parentNode = parent == null ? null : nodes.get(parent);
				if (parent == null)
					roots.push(path);
				else if (parentNode == null)
					throw new InternalError('Profiler frame "$path" arrived before its parent');
				else
					parentNode.children.push(path);
			}
			node.totalSamples += increment;
			node.revisions.set(revision, true);
			for (thread in threadIncrements) {
				var count = node.threadSamples.get(thread.id);
				node.threadSamples.set(thread.id, (count == null ? 0 : count) + thread.samples);
			}
			var file = frame.file;
			if (file != null && revision >= node.locationRevision) {
				node.file = file;
				node.line = frame.line;
				node.locationRevision = revision;
			}
			pending.set(path, true);
			parent = path;
			depth++;
		}
		// The frame's own node: the last one the walk above created or found.
		var leaf = parent == null ? null : nodes.get(parent);
		if (leaf != null)
			leaf.selfSamples += increment;
	}

	function sortedNodes():Array<ProfilerNodeValue> {
		var result = [for (node in nodes) nodeValue(node)];
		result.sort(compareNodes);
		return result;
	}

	function treeValue(node:ProfilerViewNode):ProfilerTreeValue {
		var children:Array<ProfilerTreeValue> = [];
		for (id in node.children) {
			var child = nodes.get(id);
			if (child != null)
				children.push(treeValue(child));
		}
		return {node: nodeValue(node), children: children};
	}

	static function nodeValue(node:ProfilerViewNode):ProfilerNodeValue {
		var revisions = [for (revision in node.revisions.keys()) revision];
		revisions.sort((a, b) -> a - b);
		return {
			id: node.id,
			parentId: node.parentId,
			stableKey: node.stableKey,
			name: node.name,
			depth: node.depth,
			file: node.file,
			line: node.line,
			selfSamples: node.selfSamples,
			totalSamples: node.totalSamples,
			revisions: revisions,
			threadSamples: [for (threadId => samples in node.threadSamples)
				{
					threadId: threadId,
					samples: samples
				}]
		};
	}

	static function compareNodes(left:ProfilerNodeValue, right:ProfilerNodeValue):Int {
		var depth = left.depth - right.depth;
		return depth != 0 ? depth : std.Comparison.compare(left.id, right.id);
	}
}

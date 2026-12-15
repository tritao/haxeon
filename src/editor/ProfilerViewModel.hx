package editor;

import compiler.core.InternalError;

@:nullSafety(Strict)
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
@:nullSafety(Strict)
class ProfilerViewModel {
	final nodes = new Map<String, ProfilerViewNode>();
	final roots:Array<String> = [];
	final stackSamples = new Map<String, Int>();
	final stackThreadSamples = new Map<String, Int>();
	var lastSamples = 0;

	public function new() {}

	public function reset():Void {
		nodes.clear();
		roots.truncate(0);
		stackSamples.clear();
		stackThreadSamples.clear();
		lastSamples = 0;
	}

	public function update(snapshot:Dynamic):{state:Dynamic, delta:Dynamic} {
		var samples:Int = fieldInt(snapshot, "samples");
		if (samples < lastSamples)
			reset();
		lastSamples = samples;
		var changed = new Map<String, Bool>();
		for (stack in dynamicArray(snapshot, "stacks")) {
			var key = stringField(stack, "key");
			// A stack without a key cannot be told from the others across snapshots.
			if (key == null)
				continue;
			var total:Int = fieldInt(stack, "samples"),
				previous = stackSamples.get(key);
			if (previous == null)
				previous = 0;
			var increment = total - previous;
			stackSamples.set(key, total);
			if (increment <= 0)
				continue;
			var threadIncrements:Array<{id:Int, samples:Int}> = [];
			for (thread in dynamicArray(stack, "threadSamples")) {
				var id = fieldInt(thread, "threadId"),
					count = fieldInt(thread, "samples"),
					threadKey = key + "#" + id,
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
			for (frame in dynamicArray(stack, "frameDetails")) {
				var stableKey = stringField(frame, "stableKey");
				// The path is built from the keys; a frame without one ends it, its callers keeping the samples.
				if (stableKey == null)
					break;
				var name = stringField(frame, "name") ?? stableKey,
					revision:Int = fieldInt(frame, "revision");
				path = path == "" ? stableKey : path + ">" + stableKey;
				var node = nodes.get(path);
				if (node == null) {
					node = new ProfilerViewNode(path, parent, stableKey, name, depth);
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
				var file = stringField(frame, "file");
				if (file != null && revision >= node.locationRevision) {
					node.file = file;
					node.line = Reflect.field(frame, "line");
					node.locationRevision = revision;
				}
				changed.set(path, true);
				parent = path;
				depth++;
			}
			// The frame's own node: the last one the walk above created or found.
			var leaf = parent == null ? null : nodes.get(parent);
			if (leaf != null)
				leaf.selfSamples += increment;
		}
		var flame = sortedNodes(),
			changedValues:Array<Dynamic> = [];
		for (id in changed.keys()) {
			var n = nodes.get(id);
			if (n != null)
				changedValues.push(nodeValue(n));
		}
		changedValues.sort(compareNodes);
		var callTree:Array<Dynamic> = [];
		for (id in roots) {
			var n = nodes.get(id);
			if (n != null)
				callTree.push(treeValue(n));
		}
		return {
			state: {
				callTree: callTree,
				flameGraph: flame,
				health: health(snapshot),
				revisionMarkers: dynamicArray(snapshot, "metadataChanges")
			},
			delta: {
				samples: samples,
				nodes: changedValues,
				health: health(snapshot),
				revisionMarkers: dynamicArray(snapshot, "metadataChanges")
			}
		};
	}

	function sortedNodes():Array<Dynamic> {
		var result = [for (node in nodes) nodeValue(node)];
		result.sort(compareNodes);
		return result;
	}

	function treeValue(node:ProfilerViewNode):Dynamic {
		var children:Array<Dynamic> = [];
		for (id in node.children) {
			var child = nodes.get(id);
			if (child != null)
				children.push(treeValue(child));
		}
		return {node: nodeValue(node), children: children};
	}

	static function nodeValue(node:ProfilerViewNode):Dynamic {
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

	static function compareNodes(left:Dynamic, right:Dynamic):Int {
		var depth = fieldInt(left, "depth") - fieldInt(right, "depth");
		if (depth != 0)
			return depth;
		return Reflect.compare(Reflect.field(left, "id"), Reflect.field(right, "id"));
	}

	static function health(snapshot:Dynamic):Dynamic
		return {
			bufferCapacity: Reflect.field(snapshot, "bufferCapacity"),
			bufferUsed: Reflect.field(snapshot, "bufferUsed"),
			bufferUtilization: Reflect.field(snapshot, "bufferUtilization"),
			requestedSampleRate: Reflect.field(snapshot, "requestedSampleRate"),
			metadataRefreshMs: Reflect.field(snapshot, "metadataRefreshMs"),
			stalls: Reflect.field(snapshot, "stalls"),
			sentBytes: Reflect.field(snapshot, "sentBytes"),
			malformedSegments: Reflect.field(snapshot, "malformedSegments"),
			generatedBytes: Reflect.field(snapshot, "generatedBytes"),
			gcSamples: Reflect.field(snapshot, "gcSamples"),
			threads: Reflect.field(snapshot, "threads"),
			gcStats: Reflect.field(snapshot, "gcStats"),
			nativeSymbolCount: Reflect.field(snapshot, "nativeSymbolCount")
		};

	static function dynamicArray(value:Dynamic, field:String):Array<Dynamic> {
		var result:Dynamic = Reflect.field(value, field);
		return result == null ? [] : cast result;
	}

	static function stringField(value:Dynamic, field:String):Null<String> {
		var result:Dynamic = Reflect.field(value, field);
		return (result is String) ? result : null;
	}

	static function fieldInt(value:Dynamic, field:String):Int {
		var result:Dynamic = Reflect.field(value, field);
		return result == null ? 0 : cast result;
	}
}

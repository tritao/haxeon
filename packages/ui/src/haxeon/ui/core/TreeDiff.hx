package haxeon.ui.core;

import haxeon.ui.IntIndex;
import haxeon.ui.LayoutChanges;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.style.ComputedStyle;

/** Per-submit style invalidation counts, compared by stable render-node ID. */
class TreeDiff {
	/** Nodes whose resolved style changed. */
	public var styleChangedNodes(default, null):Int;

	/** Nodes whose resolved style stayed the same. */
	public var styleUnchangedNodes(default, null):Int;

	/** What the changes invalidated, combined over every node. */
	public var invalidationFlags(default, null):UiDirtyFlag;

	/** Nodes whose layout had to be recomputed. */
	public var layoutInvalidatedNodes(default, null):Int;

	/** Nodes whose text had to be laid out again. */
	public var textLayoutInvalidatedNodes(default, null):Int;

	/** Nodes that had to be repainted. */
	public var paintInvalidatedNodes(default, null):Int;

	/** Nodes whose compositing changed. */
	public var compositeInvalidatedNodes(default, null):Int;

	/** Nodes whose accessibility information changed. */
	public var semanticsInvalidatedNodes(default, null):Int;

	/** Nodes whose hit-testing geometry changed. */
	public var hitGeometryInvalidatedNodes(default, null):Int;
	/** Whether the retained node topology changed since the previous submit. */
	public var treeChanged(default, null):Bool;
	/** Whether this frame requires a fresh native layout/render snapshot. */
	public var nativeLayoutRequired(default, null):Bool;

	function new(styleChangedNodes:Int, styleUnchangedNodes:Int, invalidationFlags:UiDirtyFlag,
			layoutInvalidatedNodes:Int, textLayoutInvalidatedNodes:Int,
			paintInvalidatedNodes:Int, compositeInvalidatedNodes:Int,
			semanticsInvalidatedNodes:Int, hitGeometryInvalidatedNodes:Int,
			treeChanged:Bool, nativeLayoutRequired:Bool) {
		this.styleChangedNodes = styleChangedNodes;
		this.styleUnchangedNodes = styleUnchangedNodes;
		this.invalidationFlags = invalidationFlags;
		this.layoutInvalidatedNodes = layoutInvalidatedNodes;
		this.textLayoutInvalidatedNodes = textLayoutInvalidatedNodes;
		this.paintInvalidatedNodes = paintInvalidatedNodes;
		this.compositeInvalidatedNodes = compositeInvalidatedNodes;
		this.semanticsInvalidatedNodes = semanticsInvalidatedNodes;
		this.hitGeometryInvalidatedNodes = hitGeometryInvalidatedNodes;
		this.treeChanged = treeChanged;
		this.nativeLayoutRequired = nativeLayoutRequired;
	}

	/** Classifies current nodes against their prior submitted inputs, visiting every node. */
	internal static function compare(previous:Null<RenderNode>, current:Null<RenderNode>,
			?previousById:Map<Int, RenderNode>, ?currentById:Map<Int, RenderNode>,
			?priorOverrides:Map<Int, RenderNode>, ?frame:TreeDiffFrame):TreeDiff {
		var previousIndex = previousById == null ? new Map<Int, RenderNode>():previousById;
		var currentIndex = currentById == null ? new Map<Int, RenderNode>():currentById;
		if (frame == null) {
			previousIndex.clear();
			if (previous != null) previous.walk(node -> previousIndex.set(node.id.value, node));
		}
		currentIndex.clear();
		// Nodes rebuilt in place are in `previous` already, as their replacements: what they replaced is the real prior.
		if (priorOverrides != null)
			for (id => node in priorOverrides)
				previousIndex.set(id, node);

		var result = new TreeDiff(0, 0, UiDirtyFlag.empty(), 0, 0, 0, 0, 0, 0,
			previous == null && current != null, false);
		if (frame != null) frame.beginVisit();
		var matched = current == null ? 0 : compareNode(current, previousIndex, currentIndex, frame, result);
		// Every visited prior was matched by ID; a smaller count means a node was removed.
		if (previous != null && !result.treeChanged && matched != previousIndex.size()) result.treeChanged = true;
		if (frame != null) frame.keepVisited(true);
		return finish(result);
	}

	/**
	 * Classifies only what the frame touched (ADR 0011): the nodes `frame.context` recorded, the current nodes of the
	 * comparison priors and of content whose version moved, each with its ancestors; a child new or moved under its
	 * parent is compared with its subtree. A node none of them reaches is as it was submitted. `currentIndex` and the
	 * frame's topology are kept from the last comparison of the same root and updated here, nodes that left the tree
	 * taken out of both.
	 */
	internal static function compareTouched(current:RenderNode, previousIndex:Map<Int, RenderNode>,
			currentIndex:Map<Int, RenderNode>, priorOverrides:Map<Int, RenderNode>, frame:TreeDiffFrame):TreeDiff {
		for (id => node in priorOverrides)
			previousIndex.set(id, node);
		var result = new TreeDiff(0, 0, UiDirtyFlag.empty(), 0, 0, 0, 0, 0, 0, false, false);
		frame.beginVisit();
		for (node in frame.context.touchedNodes()) frame.mark(node, current);
		for (id => _ in priorOverrides) {
			var live = currentIndex.get(id);
			if (live != null) frame.mark(live, current);
		}
		frame.markChangedContent(currentIndex, current);
		if (frame.marked(current)) visitTouched(current, false, previousIndex, currentIndex, frame, result);
		if (frame.unmountRemoved(currentIndex)) result.treeChanged = true;
		frame.keepVisited(false);
		return finish(result);
	}

	static function finish(result:TreeDiff):TreeDiff {
		if (result.treeChanged) result.invalidationFlags |= UiDirtyFlag.NeedsBuild;
		var nativeWork = UiDirtyFlag.NeedsBuild | UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
			| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsHitGeometry;
		result.nativeLayoutRequired = ((result.invalidationFlags & nativeWork) != UiDirtyFlag.empty());
		return result;
	}

	static function visitTouched(node:RenderNode, whole:Bool, previousIndex:Map<Int, RenderNode>,
			currentIndex:Map<Int, RenderNode>, frame:TreeDiffFrame, result:TreeDiff):Void {
		compareOne(node, previousIndex, currentIndex, frame, result);
		for (child in node.children) {
			if (whole || frame.marked(child)) visitTouched(child, whole, previousIndex, currentIndex, frame, result);
			// One that was not this node's child, or is another node than the one indexed, came with its subtree.
			else if (frame.topology.parent(child.id.value) != node.id.value
				|| currentIndex.get(child.id.value) != child)
				visitTouched(child, true, previousIndex, currentIndex, frame, result);
		}
	}

	/** A direct walk avoids a visitor environment and boxed captured counters on every frame. */
	static function compareNode(node:RenderNode, previousIndex:Map<Int, RenderNode>, currentIndex:Map<Int, RenderNode>,
			frame:Null<TreeDiffFrame>, result:TreeDiff):Int {
		var matched = compareOne(node, previousIndex, currentIndex, frame, result) ? 1 : 0;
		for (child in node.children) matched += compareNode(child, previousIndex, currentIndex, frame, result);
		return matched;
	}

	/** Compares `node` alone with its prior, and returns whether it had one. */
	static function compareOne(node:RenderNode, previousIndex:Map<Int, RenderNode>, currentIndex:Map<Int, RenderNode>,
			frame:Null<TreeDiffFrame>, result:TreeDiff):Bool {
		currentIndex.set(node.id.value, node);
		if (frame != null) {
			frame.visit(node);
			// A node made without its context (`new RenderNode`) joins it once submitted, so its later edits are announced.
			if (node.builtBy == null) node.builtBy = frame.context;
		}
		node.syncPaintKind();
		var prior = previousIndex.get(node.id.value);
		var content = node.layout.intrinsicContent;
		if (frame != null && !frame.preserveRevisions && content != null) {
			var version = content.getVersion();
			if (version != node.layout.measureVersion) {
				if (prior != null && prior.layout == node.layout) {
					prior = frame.context.comparisonPrior(prior);
					previousIndex.set(node.id.value, prior);
				}
				node.layout.measureVersion = version;
			}
		}
		if (prior == null) {
			result.treeChanged = true;
		} else {
			var priorParent = frame != null ? frame.topology.parent(node.id.value) : prior.parent == null
				? 0 : prior.parent.id.value;
			var currentParent = node.parent == null ? 0 : node.parent.id.value;
			if (priorParent != currentParent || prior.layout.visualKind != node.layout.visualKind
				|| !sameChildOrder(prior, node, frame == null ? null : frame.topology))
				result.treeChanged = true;
		}
		if (frame != null && !frame.preserveRevisions && (prior == null || !frame.topology.sameChildren(node)))
			frame.changes.children.set(node.id.value, 0);
		var diff = StyleDiff.compare(prior == null ? null : prior.computedStyle, node.computedStyle);
		if (frame == null || !frame.preserveRevisions) node.syncRevisions(prior, diff, false);
		var flags = node.invalidationFlags;
		if (diff.changed)
			result.styleChangedNodes++;
		else
			result.styleUnchangedNodes++;
		result.invalidationFlags |= flags;
		if (flags.contains(UiDirtyFlag.NeedsLayout)) result.layoutInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsTextLayout)) result.textLayoutInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsPaint)) result.paintInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsComposite)) result.compositeInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsSemantics)) result.semanticsInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsHitGeometry)) result.hitGeometryInvalidatedNodes++;
		return prior != null;
	}

	/** Classify announced edits made by geometry callbacks against their existing comparison priors. */
	internal static function collectLayoutEdits(current:Map<Int, RenderNode>, priors:Map<Int, RenderNode>,
			changes:LayoutChanges):Void {
		for (id => prior in priors) {
			var node = current.get(id);
			if (node == null) continue;
			node.syncRevisions(prior, StyleDiff.compare(prior.computedStyle, node.computedStyle), true);
			node.syncSceneRevisions();
			if ((node.invalidationFlags & UiDirtyFlag.NativeInputs) != UiDirtyFlag.empty()) changes.inputs.set(id, 0);
			if (!sameChildOrder(prior, node)) changes.children.set(id, 0);
		}
	}

	static function sameChildOrder(previous:RenderNode, current:RenderNode, ?topology:RenderTreeTopology):Bool {
		if (topology != null) return topology.sameChildren(current);
		if (previous.children.length != current.children.length)
			return false;
		for (index in 0...current.children.length)
			if (previous.children[index].id.value != current.children[index].id.value)
				return false;
		return true;
	}
}

/** Reused comparison inputs keep the frame visitor's capture fixed as the native boundary gains data. */
internal class TreeDiffFrame {
	public final context:BuildContext;
	public final changes:LayoutChanges;
	/** The submitted tree's shape, kept across comparisons of one root and updated by each. */
	internal final topology:RenderTreeTopology = new RenderTreeTopology();
	public var preserveRevisions:Bool = false;
	/** The nodes the last comparison visited, in visiting order. */
	public final visited:Array<RenderNode> = [];
	/** The nodes carrying intrinsic content, whose version is read each frame. */
	final contentIds:Map<Int, Bool> = new Map();
	/** This comparison's marks: the nodes on a path to something touched, and the nodes visited. */
	final markedIds:IntIndex = new IntIndex();
	final visitedIds:IntIndex = new IntIndex();
	final removed:Array<Int> = [];

	internal function new(context:BuildContext, changes:LayoutChanges) {
		this.context = context;
		this.changes = changes;
	}

	internal function beginVisit():Void {
		visited.resize(0);
		removed.resize(0);
		markedIds.clear();
		visitedIds.clear();
	}

	internal function visit(node:RenderNode):Void {
		visited.push(node);
		visitedIds.set(node.id.value, 0);
	}

	internal inline function marked(node:RenderNode):Bool return markedIds.get(node.id.value) >= 0;

	inline function wasVisited(node:RenderNode):Bool return visitedIds.get(node.id.value) >= 0;

	/** Marks `node` and its ancestors when it is in the tree under `root`. */
	internal function mark(node:RenderNode, root:RenderNode):Void {
		var top = node;
		while (top.parent != null) top = top.parent;
		if (top != root) return;
		var at:Null<RenderNode> = node;
		while (at != null && !marked(at)) {
			markedIds.set(at.id.value, 0);
			at = at.parent;
		}
	}

	/** Marks the content nodes whose content's version moved since they were compared. */
	internal function markChangedContent(currentIndex:Map<Int, RenderNode>, root:RenderNode):Void {
		for (id => _ in contentIds) {
			var node = currentIndex.get(id);
			var content = node == null ? null : node.layout.intrinsicContent;
			if (node != null && content != null && content.getVersion() != node.layout.measureVersion) mark(node, root);
		}
	}

	/**
	 * Takes out of `currentIndex` the nodes that left the tree: those a visited node had as children and no longer
	 * has, with their subtrees, unless the comparison met them elsewhere. Returns whether any left.
	 */
	internal function unmountRemoved(currentIndex:Map<Int, RenderNode>):Bool {
		for (node in visited) {
			var before = topology.childrenOf(node.id.value);
			if (before == null || topology.sameChildren(node)) continue;
			childIds.clear();
			for (child in node.children) childIds.set(child.id.value, 0);
			for (child in before) if (childIds.get(child) < 0) unmount(child, currentIndex);
		}
		return removed.length > 0;
	}

	final childIds:IntIndex = new IntIndex();

	function unmount(id:Int, currentIndex:Map<Int, RenderNode>):Void {
		var node = currentIndex.get(id);
		if (node != null && wasVisited(node)) return;
		currentIndex.remove(id);
		removed.push(id);
		var children = topology.childrenOf(id);
		if (children != null) for (child in children) unmount(child, currentIndex);
	}

	/** Records the shape and content of what was visited; `everything` when the visit covered the whole tree. */
	internal function keepVisited(everything:Bool):Void {
		if (everything) {
			topology.clear();
			contentIds.clear();
		}
		for (id in removed) {
			topology.remove(id);
			contentIds.remove(id);
		}
		for (node in visited) {
			topology.set(node);
			if (node.layout.intrinsicContent != null) contentIds.set(node.id.value, true);
			else contentIds.remove(node.id.value);
		}
	}

	/**
	 * Checks what a comparison of touched nodes kept against the tree: every node indexed as itself and recorded with
	 * its parent and children, nothing else indexed, every content node known and, unless visited, at its content's
	 * version. Returns the first differences found.
	 */
	internal function differencesFromTree(root:RenderNode, currentIndex:Map<Int, RenderNode>):Array<String> {
		var found:Array<String> = [];
		var count = 0;
		root.walk(node -> {
			count++;
			if (found.length >= 5) return;
			var id = node.id.value;
			var parent = node.parent == null ? 0 : node.parent.id.value;
			var content = node.layout.intrinsicContent;
			if (currentIndex.get(id) != node) found.push('node $id is not indexed as itself');
			else if (!topology.has(id) || topology.parent(id) != parent || !topology.sameChildren(node))
				found.push('node $id has another parent or other children recorded');
			else if ((content != null) != contentIds.exists(id)) found.push('node $id has content kept wrongly');
			else if (content != null && !wasVisited(node) && content.getVersion() != node.layout.measureVersion)
				found.push('node $id has content whose version moved unseen');
		});
		var indexed = 0;
		for (_ in currentIndex) indexed++;
		if (found.length == 0 && indexed != count) found.push('$indexed nodes are indexed for $count in the tree');
		return found;
	}
}

/** The shape of a submitted tree, by node ID. Rebuilding reparents retained nodes, so their old place cannot be read live. */
internal class RenderTreeTopology {
	final entries:Map<Int, TopologyEntry> = new Map();

	public function new() {}

	public function clear():Void entries.clear();

	public function has(id:Int):Bool return entries.exists(id);

	public function set(node:RenderNode):Void {
		var entry = entries.get(node.id.value);
		if (entry == null) {
			entry = new TopologyEntry();
			entries.set(node.id.value, entry);
		}
		entry.parent = node.parent == null ? 0 : node.parent.id.value;
		entry.children.resize(0);
		for (child in node.children) entry.children.push(child.id.value);
	}

	public function remove(id:Int):Void entries.remove(id);

	public function parent(id:Int):Int {
		var entry = entries.get(id);
		return entry == null ? 0 : entry.parent;
	}

	public function childrenOf(id:Int):Null<Array<Int>> {
		var entry = entries.get(id);
		return entry == null ? null : entry.children;
	}

	public function sameChildren(node:RenderNode):Bool {
		var entry = entries.get(node.id.value);
		if (entry == null || entry.children.length != node.children.length) return false;
		for (index in 0...node.children.length)
			if (entry.children[index] != node.children[index].id.value) return false;
		return true;
	}
}

private class TopologyEntry {
	public var parent:Int = 0;
	public final children:Array<Int> = [];

	public function new() {}
}

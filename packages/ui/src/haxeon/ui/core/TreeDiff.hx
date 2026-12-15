package haxeon.ui.core;

import haxeon.ui.IntIndex;
import haxeon.ui.IntNodeMap;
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

	/** Classifies `current` against `previous`, visiting both whole: for a comparison outside a frame. */
	internal static function compare(previous:Null<RenderNode>, current:Null<RenderNode>):TreeDiff {
		var previousIndex = new IntNodeMap<RenderNode>(64);
		if (previous != null) previous.walk(node -> previousIndex.set(node.id.value, node));
		var result = new TreeDiff(0, 0, UiDirtyFlag.empty(), 0, 0, 0, 0, 0, 0,
			previous == null && current != null, false);
		var matched = current == null ? 0 : compareNode(current, previousIndex, result);
		// Every visited prior was matched by ID; a smaller count means a node was removed.
		if (previous != null && !result.treeChanged && matched != previousIndex.size()) result.treeChanged = true;
		return finish(result);
	}

	static function compareNode(node:RenderNode, previousIndex:IntNodeMap<RenderNode>, result:TreeDiff):Int {
		var matched = compareOne(node, previousIndex.get(node.id.value), null, result) ? 1 : 0;
		for (child in node.children) matched += compareNode(child, previousIndex, result);
		return matched;
	}

	/**
	 * Classifies a frame's tree against what was submitted. `currentIndex` holds the submitted nodes by ID, as the last
	 * comparison left it, and is updated to this tree; a node's prior is what `priors` (component reruns' old subtrees
	 * and announced edits) holds for it, else the node indexed. With `whole` every node is compared, as for a new root
	 * or a verification build; otherwise only what the frame touched (ADR 0011): the nodes `frame.context` recorded,
	 * the current nodes of the priors and of content whose version moved, each with its ancestors, and a child new or
	 * moved under its parent with its subtree. A node none of them reaches is as it was submitted. Nodes that left the
	 * tree leave the index and the frame's topology.
	 */
	internal static function compareFrame(current:RenderNode, currentIndex:IntNodeMap<RenderNode>,
			priors:IntNodeMap<RenderNode>, frame:TreeDiffFrame, whole:Bool):TreeDiff {
		var result = new TreeDiff(0, 0, UiDirtyFlag.empty(), 0, 0, 0, 0, 0, 0, false, false);
		frame.beginVisit();
		var hasPriors = priors.size() > 0;
		if (whole) visitTouched(current, true, priors, hasPriors, currentIndex, frame, result);
		else {
			for (node in frame.context.touchedNodes()) frame.mark(node, current);
			if (hasPriors) {
				priors.forEach((id, _) -> {
					var live = currentIndex.get(id);
					if (live != null) frame.mark(live, current);
				});
			}
			frame.markChangedContent(currentIndex, current);
			if (frame.marked(current)) visitTouched(current, false, priors, hasPriors, currentIndex, frame, result);
		}
		if (whole ? frame.unmountUnvisited(currentIndex) : frame.unmountRemoved(currentIndex)) result.treeChanged =
			true;
		frame.keepVisited(whole);
		return finish(result);
	}

	static function finish(result:TreeDiff):TreeDiff {
		if (result.treeChanged) result.invalidationFlags |= UiDirtyFlag.NeedsBuild;
		var nativeWork = UiDirtyFlag.NeedsBuild | UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
			| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsHitGeometry;
		result.nativeLayoutRequired = ((result.invalidationFlags & nativeWork) != UiDirtyFlag.empty());
		return result;
	}

	static function visitTouched(node:RenderNode, whole:Bool, priors:IntNodeMap<RenderNode>, hasPriors:Bool,
			currentIndex:IntNodeMap<RenderNode>, frame:TreeDiffFrame, result:TreeDiff):Void {
		var id = node.id.value;
		var kept = currentIndex.get(id);
		var prior = hasPriors ? priors.get(id) : null;
		if (prior == null) prior = kept;
		if (kept != null) {
			frame.noteVisitedExisting(node);
			if (kept != node) {
				frame.replace(id, kept);
				// A node built again in the place of another takes its place in layout, which compares the two for its marks.
				node.layout.adopt(kept.layout);
				currentIndex.set(id, node);
			}
		} else {
			currentIndex.set(id, node);
		}
		compareOne(node, prior, frame, result);
		var children = node.children;
		if (whole) {
			for (index in 0...children.length)
				visitTouched(children[index], true, priors, hasPriors, currentIndex, frame, result);
		} else {
			for (index in 0...children.length) {
				var child = children[index];
				if (frame.marked(child))
					visitTouched(child, false, priors, hasPriors, currentIndex, frame, result);
				// One that was not this node's child, or is another node than the one indexed, came with its subtree.
				else if (frame.topology.parent(child.id.value) != id || currentIndex.get(child.id.value) != child)
					visitTouched(child, true, priors, hasPriors, currentIndex, frame, result);
			}
		}
	}

	/** Compares `node` alone with `prior`, how it was submitted, and returns whether it had one. */
	static function compareOne(node:RenderNode, prior:Null<RenderNode>, frame:Null<TreeDiffFrame>,
			result:TreeDiff):Bool {
		if (frame != null) {
			frame.visit(node);
			// A node made without its context (`new RenderNode`) joins it once submitted, so its later edits are announced.
			if (node.builtBy == null) node.builtBy = frame.context;
		}
		node.syncPaintKind();
		var content = node.layout.intrinsicContent;
		if (frame != null && !frame.preserveRevisions && content != null) {
			var version = content.getVersion();
			if (version != node.layout.measureVersion) {
				if (prior != null && prior.layout == node.layout) prior = frame.context.comparisonPrior(prior);
				node.layout.measureVersion = version;
			}
		}
		if (prior == null) {
			result.treeChanged = true;
			if (hasAnyStyleProperty(node.computedStyle))
				result.styleChangedNodes++;
			else
				result.styleUnchangedNodes++;
			if (frame == null || !frame.preserveRevisions) {
				node.syncRevisions(null, StyleDiff.compare(null, null), false);
				result.invalidationFlags |= node.invalidationFlags;
				result.layoutInvalidatedNodes++;
				result.textLayoutInvalidatedNodes++;
				result.paintInvalidatedNodes++;
				result.compositeInvalidatedNodes++;
				result.semanticsInvalidatedNodes++;
				result.hitGeometryInvalidatedNodes++;
			} else {
				accumulateFlags(node.invalidationFlags, result);
			}
			return false;
		}
		if (!result.treeChanged) {
			if (prior.layout.visualKind != node.layout.visualKind) {
				result.treeChanged = true;
			} else if (frame != null) {
				if (!frame.topology.sameParentAndChildren(node)) result.treeChanged = true;
			} else {
				var priorParent = prior.parent == null ? 0 : prior.parent.id.value;
				var currentParent = node.parent == null ? 0 : node.parent.id.value;
				if (priorParent != currentParent || !sameChildOrder(prior, node, null))
					result.treeChanged = true;
			}
		}
		var diff = StyleDiff.compare(prior.computedStyle, node.computedStyle);
		if (frame == null || !frame.preserveRevisions) node.syncRevisions(prior, diff, false);
		if (diff.changed)
			result.styleChangedNodes++;
		else
			result.styleUnchangedNodes++;
		accumulateFlags(node.invalidationFlags, result);
		return true;
	}

	static function hasAnyStyleProperty(style:Null<ComputedStyle>):Bool {
		if (style == null) return false;
		var codes = @:privateAccess style.codes;
		var len = codes.length;
		var index = 0;
		while (index < len) {
			if (codes.getUInt16(index) != 0) return true;
			index += 2;
		}
		return false;
	}

	static inline function accumulateFlags(flags:UiDirtyFlag, result:TreeDiff):Void {
		result.invalidationFlags |= flags;
		if (flags.contains(UiDirtyFlag.NeedsLayout)) result.layoutInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsTextLayout)) result.textLayoutInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsPaint)) result.paintInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsComposite)) result.compositeInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsSemantics)) result.semanticsInvalidatedNodes++;
		if (flags.contains(UiDirtyFlag.NeedsHitGeometry)) result.hitGeometryInvalidatedNodes++;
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
	/** The submitted tree's shape, kept across comparisons of one root and updated by each. */
	internal final topology:RenderTreeTopology = new RenderTreeTopology();
	public var preserveRevisions:Bool = false;
	/** The nodes the last comparison visited, in visiting order. */
	public final visited:Array<RenderNode> = [];
	/** Subset of `visited` that already existed in `currentIndex` before this comparison. */
	final visitedExisting:Array<RenderNode> = [];
	/** The nodes carrying intrinsic content, whose version is read each frame. */
	final contentIds:IntNodeMap<RenderNode> = new IntNodeMap(32);
	/** The nodes marking window decoration regions. */
	public final decorations:IntNodeMap<RenderNode> = new IntNodeMap(16);
	/** The nodes with geometry callbacks, and those painted by Haxe (custom content, or cached), kept like decorations. */
	public final geometryNodes:IntNodeMap<RenderNode> = new IntNodeMap(32);
	public final paintNodes:IntNodeMap<RenderNode> = new IntNodeMap(32);
	/** The nodes that trap focus, which the focus manager reads instead of searching the tree. */
	public final trapNodes:IntNodeMap<RenderNode> = new IntNodeMap(16);
	/** This comparison's marks: the nodes on a path to something touched, and the nodes visited. */
	static var markCounter:Int = 0;
	var markStamp:Int = 0;
	final visitedIds:IntIndex = new IntIndex();
	/** The ids the last comparison took out of the tree, subtrees included; a node moved elsewhere is not one. */
	public final removed:Array<Int> = [];
	/** The submitted nodes this comparison found replaced by another node of their ID. */
	final replaced:IntNodeMap<RenderNode> = new IntNodeMap(32);

	internal function new(context:BuildContext) {
		this.context = context;
	}

	internal function beginVisit():Void {
		visited.truncate(0);
		visitedExisting.truncate(0);
		removed.truncate(0);
		if (replaced.size() > 0) replaced.clear();
		markStamp = ++markCounter;
		visitedIds.clear();
	}

	internal inline function noteVisitedExisting(node:RenderNode):Void visitedExisting.push(node);

	internal function replace(id:Int, submitted:RenderNode):Void replaced.set(id, submitted);

	/** Lets go of every node kept from earlier comparisons, as when the context releases its tree; the next compares whole. */
	internal function release():Void {
		visited.truncate(0);
		visitedExisting.truncate(0);
		removed.truncate(0);
		replaced.clear();
		decorations.clear();
		geometryNodes.clear();
		paintNodes.clear();
		trapNodes.clear();
		contentIds.clear();
		topology.clear();
	}

	/** Puts the nodes of `kept` still mounted in `index` into `out`, in tree order. */
	internal function mountedInTreeOrder(kept:IntNodeMap<RenderNode>, index:IntNodeMap<RenderNode>,
			out:Array<RenderNode>):Void {
		out.truncate(0);
		if (kept.size() == 0) return;
		kept.forEach((id, node) -> if (index.get(id) == node && node.layout.isLaidOut()) out.push(node));
		if (out.length > 1) out.sort(compareTreeOrder);
	}

	static function compareTreeOrder(a:RenderNode, b:RenderNode):Int
		return a.layout.precedes(b.layout) ? -1 : b.layout.precedes(a.layout) ? 1 : 0;

	/** The node submitted with `id`: the one the last comparison replaced, or the one still indexed. */
	internal function submittedNode(id:Int, currentIndex:IntNodeMap<RenderNode>):Null<RenderNode> {
		var node = replaced.get(id);
		return node != null ? node : currentIndex.get(id);
	}

	/** Takes out of `currentIndex` every node this whole comparison did not meet. Returns whether any left. */
	internal function unmountUnvisited(currentIndex:IntNodeMap<RenderNode>):Bool {
		currentIndex.forEach((id, node) -> if (!wasVisited(node)) removed.push(id));
		for (id in removed) currentIndex.remove(id);
		return removed.length > 0;
	}

	internal function visit(node:RenderNode):Void {
		visited.push(node);
		visitedIds.set(node.id.value, 0);
	}

	internal inline function marked(node:RenderNode):Bool return node.diffMarkedStamp == markStamp;

	inline function wasVisited(node:RenderNode):Bool return visitedIds.get(node.id.value) >= 0;

	/** Marks `node` and its ancestors when it is in the tree under `root`. */
	internal function mark(node:RenderNode, root:RenderNode):Void {
		if (marked(node)) return;
		var top = node;
		while (top.parent != null) top = top.parent;
		if (top != root) return;
		var at:Null<RenderNode> = node;
		while (at != null && !marked(at)) {
			at.diffMarkedStamp = markStamp;
			at = at.parent;
		}
	}

	/** Marks the content nodes whose content's version moved since they were compared. */
	internal function markChangedContent(currentIndex:IntNodeMap<RenderNode>, root:RenderNode):Void {
		if (contentIds.size() == 0) return;
		contentIds.forEach((id, _) -> {
			var node = currentIndex.get(id);
			var content = node == null ? null : node.layout.intrinsicContent;
			if (node != null && content != null && content.getVersion() != node.layout.measureVersion) mark(node, root);
		});
	}

	/**
	 * Takes out of `currentIndex` the nodes that left the tree: those a visited node had as children and no longer
	 * has, with their subtrees, unless the comparison met them elsewhere. Returns whether any left.
	 */
	internal function unmountRemoved(currentIndex:IntNodeMap<RenderNode>):Bool {
		for (node in visitedExisting) {
			var before = topology.childrenOf(node.id.value);
			if (before == null || sameChildIds(before, node.children)) continue;
			childIds.clear();
			for (child in node.children) childIds.set(child.id.value, 0);
			for (child in before) if (childIds.get(child) < 0) unmount(child, currentIndex);
		}
		return removed.length > 0;
	}

	static function sameChildIds(before:Array<Int>, current:Array<RenderNode>):Bool {
		var len = current.length;
		if (before.length != len) return false;
		for (index in 0...len)
			if (before[index] != current[index].id.value) return false;
		return true;
	}

	final childIds:IntIndex = new IntIndex();

	function unmount(id:Int, currentIndex:IntNodeMap<RenderNode>):Void {
		if (wasVisitedId(id)) return;
		currentIndex.remove(id);
		removed.push(id);
		var children = topology.childrenOf(id);
		if (children != null) for (child in children) unmount(child, currentIndex);
	}

	/** Records the shape and content of what was visited; `everything` when the visit covered the whole tree. */
	internal function keepVisited(everything:Bool):Void {
		if (everything) {
			// The tree's shape is kept, entry by entry, and only what the comparison did not meet is dropped below: clearing
			// it made every node's entry again after each whole comparison.
			if (contentIds.size() > 0) contentIds.clear();
			if (decorations.size() > 0) decorations.clear();
			if (geometryNodes.size() > 0) geometryNodes.clear();
			if (paintNodes.size() > 0) paintNodes.clear();
			if (trapNodes.size() > 0) trapNodes.clear();
		}
		if (removed.length > 0) {
			var hasContent = !everything && contentIds.size() > 0;
			var hasDeco = !everything && decorations.size() > 0;
			var hasGeo = !everything && geometryNodes.size() > 0;
			var hasPaint = !everything && paintNodes.size() > 0;
			var hasTrap = !everything && trapNodes.size() > 0;
			for (id in removed) {
				topology.remove(id);
				if (hasContent) contentIds.remove(id);
				if (hasDeco) decorations.remove(id);
				if (hasGeo) geometryNodes.remove(id);
				if (hasPaint) paintNodes.remove(id);
				if (hasTrap) trapNodes.remove(id);
			}
		}
		var hasContent = !everything && contentIds.size() > 0;
		var hasDeco = !everything && decorations.size() > 0;
		var hasGeo = !everything && geometryNodes.size() > 0;
		var hasPaint = !everything && paintNodes.size() > 0;
		var hasTrap = !everything && trapNodes.size() > 0;
		for (node in visited) {
			var id = node.id.value;
			var isNew = topology.set(node);
			if (node.layout.intrinsicContent != null) contentIds.set(id, node);
			else if (!isNew && hasContent) contentIds.remove(id);
			if (node.windowDecoration != null) decorations.set(id, node);
			else if (!isNew && hasDeco) decorations.remove(id);
			if (node.resolvedHandlerCount() > 0) geometryNodes.set(id, node);
			else if (!isNew && hasGeo) geometryNodes.remove(id);
			if (node.layout.visualKind == haxeon.ui.LayoutNode.LayoutVisualKind.Custom
				|| node.cachePolicy != CachePolicy.None) paintNodes.set(id, node);
			else if (!isNew && hasPaint) paintNodes.remove(id);
			if (node.focusTrap) trapNodes.set(id, node);
			else if (!isNew && hasTrap) trapNodes.remove(id);
		}
		if (everything)
			topology.retainOnly(wasVisitedId, unvisitedIds);
	}

	final unvisitedIds:Array<Int> = [];

	function wasVisitedId(id:Int):Bool return visitedIds.get(id) >= 0;

	/**
	 * Checks what a comparison of touched nodes kept against the tree: every node indexed as itself and recorded with
	 * its parent and children, nothing else indexed, every content node known and, unless visited, at its content's
	 * version. Returns the first differences found.
	 */
	internal function differencesFromTree(root:RenderNode, currentIndex:IntNodeMap<RenderNode>):Array<String> {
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
			else if ((node.windowDecoration != null) != (decorations.get(id) == node))
				found.push('node $id has a window decoration kept wrongly');
			else if (content != null && !wasVisited(node) && content.getVersion() != node.layout.measureVersion)
				found.push('node $id has content whose version moved unseen');
		});
		var indexed = currentIndex.size();
		if (found.length == 0 && indexed != count) found.push('$indexed nodes are indexed for $count in the tree');
		return found;
	}
}

/** The shape of a submitted tree, by node ID. Rebuilding reparents retained nodes, so their old place cannot be read live. */
internal class RenderTreeTopology {
	final entries:IntNodeMap<TopologyEntry> = new IntNodeMap(256);
	// Only numeric child IDs are kept here. An entry belongs to a single submitted tree.
	final spareEntries:Array<TopologyEntry> = [];

	public function new() {}

	public function clear():Void {
		entries.clear();
		spareEntries.truncate(0);
	}

	public function has(id:Int):Bool return entries.exists(id);

	public function set(node:RenderNode):Bool {
		var entry = entries.get(node.id.value);
		var isNew = entry == null;
		if (entry == null) {
			entry = spareEntries.pop();
			if (entry == null) entry = new TopologyEntry();
			entries.set(node.id.value, entry);
		}
		var parent = node.parent;
		entry.parent = parent == null ? 0 : parent.id.value;
		var nodeChildren = node.children;
		if (nodeChildren.length == 0) {
			if (entry.children.length > 0) entry.children.truncate(0);
		} else {
			var children = entry.children;
			if (children == TopologyEntry.NoChildren) {
				children = [];
				entry.children = children;
			} else {
				children.truncate(0);
			}
			for (child in nodeChildren) children.push(child.id.value);
		}
		return isNew;
	}

	public function remove(id:Int):Void {
		var entry = entries.get(id);
		if (entry == null) return;
		entries.remove(id);
		if (spareEntries.length >= 256 || entry.children.length > 64) return;
		if (entry.children.length > 0) entry.children.truncate(0);
		entry.parent = 0;
		spareEntries.push(entry);
	}

	/** Forgets every node `kept` says is not: after a comparison that met the whole tree. `scratch` holds the ids it drops. */
	public function retainOnly(kept:Int->Bool, scratch:Array<Int>):Void {
		scratch.truncate(0);
		for (id in entries.keys())
			if (!kept(id))
				scratch.push(id);
		for (id in scratch) remove(id);
		scratch.truncate(0);
	}

	public function parent(id:Int):Int {
		var entry = entries.get(id);
		return entry == null ? 0 : entry.parent;
	}

	public function childrenOf(id:Int):Null<Array<Int>> {
		var entry = entries.get(id);
		return entry == null ? null : entry.children;
	}

	public function sameParentAndChildren(node:RenderNode):Bool {
		var entry = entries.get(node.id.value);
		if (entry == null) return false;
		var parent = node.parent;
		var currentParent = parent == null ? 0 : parent.id.value;
		if (entry.parent != currentParent) return false;
		var children = node.children;
		var len = children.length;
		if (entry.children.length != len) return false;
		for (index in 0...len)
			if (entry.children[index] != children[index].id.value) return false;
		return true;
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
	public static final NoChildren:Array<Int> = [];
	public var parent:Int = 0;
	public var children:Array<Int> = NoChildren;

	public function new() {}
}

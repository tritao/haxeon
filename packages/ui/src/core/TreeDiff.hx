package haxeon.ui.core;

import haxeon.ui.IntIndex;
import haxeon.ui.IntNodeMap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.style.ComputedStyle;

/** Per-submit style invalidation counts, compared by stable render-node ID. */
class TreeDiff {
	/** Nodes whose resolved style changed. */
	public private(set) var styleChangedNodes:Int;

	/** Nodes whose resolved style stayed the same. */
	public private(set) var styleUnchangedNodes:Int;

	/** What the changes invalidated, combined over every node. */
	public private(set) var invalidationFlags:UiDirtyFlag;

	/** Nodes whose layout had to be recomputed. */
	public private(set) var layoutInvalidatedNodes:Int;

	/** Nodes whose text had to be laid out again. */
	public private(set) var textLayoutInvalidatedNodes:Int;

	/** Nodes that had to be repainted. */
	public private(set) var paintInvalidatedNodes:Int;

	/** Nodes whose compositing changed. */
	public private(set) var compositeInvalidatedNodes:Int;

	/** Nodes whose accessibility information changed. */
	public private(set) var semanticsInvalidatedNodes:Int;

	/** Nodes whose hit-testing geometry changed. */
	public private(set) var hitGeometryInvalidatedNodes:Int;
	/** Whether the retained node topology changed since the previous submit. */
	public private(set) var treeChanged:Bool;
	/** Whether this frame requires a fresh native layout/render snapshot. */
	public private(set) var nativeLayoutRequired:Bool;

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
	@:allow(LiveTextTests)
	internal static function compare(previous:Null<RenderNode>, current:Null<RenderNode>):TreeDiff {
		var previousIndex = IntNodeMap<RenderNode>(64);
		previous?.walk(node -> previousIndex.set(node.id.value, node));
		var result = TreeDiff(0, 0, UiDirtyFlag.empty(), 0, 0, 0, 0, 0, 0,
			previous == null && current != null, false);
		var matched = current == null ? 0 : compareNode(current, previousIndex, result);
		// Every visited prior was matched by ID; a smaller count means a node was removed.
		if (previous != null && !result.treeChanged && matched != previousIndex.size()) result.treeChanged = true;
		return finish(result);
	}

	static function compareNode(node:RenderNode, previousIndex:IntNodeMap<RenderNode>, result:TreeDiff):Int {
		var prior = previousIndex.get(node.id.value);
		var matched = compareOne(node, prior, prior, null, result) ? 1 : 0;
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
		var result = TreeDiff(0, 0, UiDirtyFlag.empty(), 0, 0, 0, 0, 0, 0, false, false);
		frame.beginVisit();
		var hasPriors = priors.size() > 0;
		if (whole) {
			visitTouched(current, true, priors, hasPriors, currentIndex, frame, result);
		}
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
		if (whole ? frame.unmountUnvisited(currentIndex) : frame.unmountRemoved(currentIndex)) {
			result.treeChanged =
				true;
		}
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
				node.adopt(kept);
				currentIndex.set(id, node);
			}
		} else {
			currentIndex.set(id, node);
		}
		compareOne(node, prior, kept, frame, result);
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
				else if (frame.topologyParent(child) != id || currentIndex.get(child.id.value) != child)
					visitTouched(child, true, priors, hasPriors, currentIndex, frame, result);
			}
		}
	}

	/** Compares `node` alone with `prior`, how it was submitted, and returns whether it had one. */
	static function compareOne(node:RenderNode, prior:Null<RenderNode>, kept:Null<RenderNode>,
			frame:Null<TreeDiffFrame>,
			result:TreeDiff):Bool {
		if (frame != null) {
			frame.visit(node);
			// A node made without its context (`new RenderNode`) joins it once submitted, so its later edits are announced.
			if (node.builtBy == null) node.builtBy = frame.context;
		}
		node.syncPaintKind();
		var content = node.intrinsicContent;
		if (frame != null && !frame.preserveRevisions && content != null) {
			var version = content.getVersion();
			if (version != node.measureVersion) {
				if (prior != null && prior == node) prior = frame.context.comparisonPrior(prior);
				node.measureVersion = version;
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
			if (prior.visualKind != node.visualKind) {
				result.treeChanged = true;
			} else if (frame != null) {
				if (kept == null || !frame.sameParentAndChildren(kept, node)) result.treeChanged = true;
			} else {
				var priorParent = prior.parent == null ? 0 : prior.parent.id.value;
				var currentParent = node.parent == null ? 0 : node.parent.id.value;
				if (priorParent != currentParent || !sameChildOrder(prior, node))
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
		var codes = style.codes;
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

	static function sameChildOrder(previous:RenderNode, current:RenderNode):Bool {
		if (previous.children.length != current.children.length)
			return false;
		for (index in 0...current.children.length) {
			if (previous.children[index].id.value != current.children[index].id.value)
				return false;
		}
		return true;
	}
}

/** Reused comparison inputs keep the frame visitor's capture fixed as the native boundary gains data. */
internal class TreeDiffFrame {
	/** Active generation for intrusive topology stamps stored on submitted RenderNodes. */
	var topologyGeneration:Int = 1;
	public var preserveRevisions:Bool = false;
	/** The nodes the last comparison visited, in visiting order. */
	public final visited:Array<RenderNode> = [];
	/** Subset of `visited` that already existed in `currentIndex` before this comparison. */
	final visitedExisting:Array<RenderNode> = [];
	/** The nodes carrying intrinsic content, whose version is read each frame. */
	final contentIds:IntNodeMap<RenderNode> = IntNodeMap(32);
	/** The nodes marking window decoration regions. */
	public final decorations:IntNodeMap<RenderNode> = IntNodeMap(16);
	/** The nodes with geometry callbacks, and those painted by Haxe (custom content, or cached), kept like decorations. */
	public final geometryNodes:IntNodeMap<RenderNode> = IntNodeMap(32);
	public final paintNodes:IntNodeMap<RenderNode> = IntNodeMap(32);
	/** The nodes that trap focus, which the focus manager reads instead of searching the tree. */
	public final trapNodes:IntNodeMap<RenderNode> = IntNodeMap(16);
	/** This comparison's marks: the nodes on a path to something touched, and the nodes visited. */
	static var markCounter:Int = 0;
	var markStamp:Int = 0;
	final visitedIds:IntIndex = IntIndex();
	/** The ids the last comparison took out of the tree, subtrees included; a node moved elsewhere is not one. */
	public final removed:Array<Int> = [];
	/** The physical nodes removed from the tree during the last comparison, for post-commit reclamation. */
	internal final removedNodes:Array<RenderNode> = [];
	/** The submitted nodes this comparison found replaced by another node of their ID. */
	internal final replaced:IntNodeMap<RenderNode> = IntNodeMap(32);

	internal function new(public final context:BuildContext) {}

	internal function beginVisit():Void {
		visited.truncate(0);
		visitedExisting.truncate(0);
		removed.truncate(0);
		removedNodes.truncate(0);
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
		removedNodes.truncate(0);
		replaced.clear();
		decorations.clear();
		geometryNodes.clear();
		paintNodes.clear();
		trapNodes.clear();
		contentIds.clear();
		topologyGeneration++;
		geometryOrderDirty = true;
		paintOrderDirty = true;
	}

	internal var geometryOrderDirty:Bool = true;
	internal var paintOrderDirty:Bool = true;

	/** Puts the nodes of `kept` still mounted in `index` into `out`, in tree order. */
	internal function mountedInTreeOrder(kept:IntNodeMap<RenderNode>, index:IntNodeMap<RenderNode>,
			out:Array<RenderNode>):Void {
		out.truncate(0);
		if (kept.size() == 0) return;
		kept.forEach((id, node) -> if (index.get(id) == node && node.isLaidOut()) out.push(node));
		if (out.length > 1) out.sort(compareTreeOrder);
	}

	static function compareTreeOrder(a:RenderNode, b:RenderNode):Int
		return a.precedes(b) ? -1 : b.precedes(a) ? 1 : 0;

	/** The node submitted with `id`: the one the last comparison replaced, or the one still indexed. */
	internal function submittedNode(id:Int, currentIndex:IntNodeMap<RenderNode>):Null<RenderNode> {
		var node = replaced.get(id);
		return node ?? currentIndex.get(id);
	}

	/** Takes out of `currentIndex` every node this whole comparison did not meet. Returns whether any left. */
	internal function unmountUnvisited(currentIndex:IntNodeMap<RenderNode>):Bool {
		currentIndex.forEach((id, node) -> if (!wasVisited(node)) {
			node.topologyStamp = 0;
			removed.push(id);
			removedNodes.push(node);
		});
		for (id in removed) currentIndex.remove(id);
		return removed.length > 0;
	}

	internal inline function hasTopology(node:RenderNode):Bool return node.topologyStamp == topologyGeneration;

	internal inline function topologyParent(node:RenderNode):Int return node.topologyStamp == topologyGeneration
		? node.topologyParentId : 0;

	internal inline function topologyChildrenOf(node:RenderNode):Null<Array<Int>> return node.topologyStamp
		== topologyGeneration ? node.topologyChildren : null;

	internal function recordTopology(node:RenderNode):Bool {
		var isNew = node.topologyStamp != topologyGeneration;
		node.topologyStamp = topologyGeneration;
		var parent = node.parent;
		node.topologyParentId = parent == null ? 0 : parent.id.value;
		var nodeChildren = node.children;
		if (nodeChildren.length == 0) {
			if (node.topologyChildren.length > 0) node.topologyChildren.truncate(0);
		} else {
			var children = node.topologyChildren;
			if (children == RenderNode.NoChildIds) {
				children = [];
				node.topologyChildren = children;
			} else {
				children.truncate(0);
			}
			for (child in nodeChildren) children.push(child.id.value);
		}
		return isNew;
	}

	internal function sameParentAndChildren(recorded:RenderNode, current:RenderNode):Bool {
		if (recorded.topologyStamp != topologyGeneration) return false;
		var parent = current.parent;
		var currentParent = parent == null ? 0 : parent.id.value;
		if (recorded.topologyParentId != currentParent) return false;
		return sameChildren(recorded, current);
	}

	internal function sameChildren(recorded:RenderNode, current:RenderNode):Bool {
		if (recorded.topologyStamp != topologyGeneration) return false;
		var recordedChildren = recorded.topologyChildren;
		var currentChildren = current.children;
		var len = currentChildren.length;
		if (recordedChildren.length != len) return false;
		for (index in 0...len) {
			if (recordedChildren[index] != currentChildren[index].id.value) return false;
		}
		return true;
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
		while (!marked(top)) {
			var parent = top.parent;
			if (parent == null) break;
			top = parent;
		}
		if (top != root && !marked(top)) return;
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
			var content = node?.intrinsicContent;
			if (node != null && content != null && content.getVersion() != node.measureVersion) mark(node, root);
		});
	}

	/**
	 * Takes out of `currentIndex` the nodes that left the tree: those a visited node had as children and no longer
	 * has, with their subtrees, unless the comparison met them elsewhere. Returns whether any left.
	 */
	internal function unmountRemoved(currentIndex:IntNodeMap<RenderNode>):Bool {
		for (node in visitedExisting) {
			var submitted = submittedNode(node.id.value, currentIndex);
			var before = submitted == null ? null : topologyChildrenOf(submitted);
			if (before == null || sameChildIds(before, node.children)) continue;
			childIds.clear();
			for (child in node.children) childIds.set(child.id.value, 0);
			for (child in before) {
				if (childIds.get(child) < 0) unmount(child, currentIndex);
			}
		}
		return removed.length > 0;
	}

	static function sameChildIds(before:Array<Int>, current:Array<RenderNode>):Bool {
		var len = current.length;
		if (before.length != len) return false;
		for (index in 0...len) {
			if (before[index] != current[index].id.value) return false;
		}
		return true;
	}

	final childIds:IntIndex = IntIndex();

	function unmount(id:Int, currentIndex:IntNodeMap<RenderNode>):Void {
		if (wasVisitedId(id)) return;
		var submitted = submittedNode(id, currentIndex);
		var children = submitted == null ? null : topologyChildrenOf(submitted);
		if (submitted != null) {
			submitted.topologyStamp = 0;
			removedNodes.push(submitted);
		}
		currentIndex.remove(id);
		removed.push(id);
		if (children != null) {
			for (child in children) unmount(child, currentIndex);
		}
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
			geometryOrderDirty = true;
			paintOrderDirty = true;
		}
		if (!everything && removed.length > 0) {
			var hasContent = contentIds.size() > 0;
			var hasDeco = decorations.size() > 0;
			var hasGeo = geometryNodes.size() > 0;
			var hasPaint = paintNodes.size() > 0;
			var hasTrap = trapNodes.size() > 0;
			for (id in removed) {
				if (hasContent) contentIds.remove(id);
				if (hasDeco) decorations.remove(id);
				if (hasGeo && geometryNodes.remove(id)) geometryOrderDirty = true;
				if (hasPaint && paintNodes.remove(id)) paintOrderDirty = true;
				if (hasTrap) trapNodes.remove(id);
			}
		}
		if (visited.length > 0) {
			geometryOrderDirty = true;
			paintOrderDirty = true;
		}
		var hasContent = !everything && contentIds.size() > 0;
		var hasDeco = !everything && decorations.size() > 0;
		var hasGeo = !everything && geometryNodes.size() > 0;
		var hasPaint = !everything && paintNodes.size() > 0;
		var hasTrap = !everything && trapNodes.size() > 0;
		for (node in visited) {
			var id = node.id.value;
			var isNew = recordTopology(node);
			if (node.intrinsicContent != null) contentIds.set(id, node);
			else if (!isNew && hasContent) contentIds.remove(id);
			if (node.windowDecoration != null) decorations.set(id, node);
			else if (!isNew && hasDeco) decorations.remove(id);
			if (node.resolvedHandlerCount() > 0) geometryNodes.set(id, node);
			else if (!isNew && hasGeo) geometryNodes.remove(id);
			if (node.visualKind == haxeon.ui.core.RenderNode.LayoutVisualKind.Custom
				|| node.cachePolicy != CachePolicy.None) {
				paintNodes.set(id, node);
			}
			else if (!isNew && hasPaint) paintNodes.remove(id);
			if (node.focusTrap) trapNodes.set(id, node);
			else if (!isNew && hasTrap) trapNodes.remove(id);
		}
	}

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
			var content = node.intrinsicContent;
			if (currentIndex.get(id) != node) found.push('node $id is not indexed as itself');
			else if (!hasTopology(node) || topologyParent(node) != parent || !sameChildren(node, node))
				found.push('node $id has another parent or other children recorded');
			else if ((content != null) != contentIds.exists(id)) found.push('node $id has content kept wrongly');
			else if ((node.windowDecoration != null) != (decorations.get(id) == node))
				found.push('node $id has a window decoration kept wrongly');
			else if (content != null && !wasVisited(node) && content.getVersion() != node.measureVersion)
				found.push('node $id has content whose version moved unseen');
		});
		var indexed = currentIndex.size();
		if (found.length == 0 && indexed != count) found.push('$indexed nodes are indexed for $count in the tree');
		return found;
	}
}

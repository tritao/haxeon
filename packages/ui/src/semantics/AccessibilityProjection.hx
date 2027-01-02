package haxeon.ui.semantics;

import haxeon.ui.IntIndex;
import haxeon.ui.IntNodeMap;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.OrderKeys;
import haxeon.ui.Point;
import haxeon.ui.Rect;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.semantics.AccessibilityBridge.AccessibilitySnapshotClip;
import haxeon.ui.semantics.AccessibilityBridge.AccessibilitySnapshotNode;
import haxeon.ui.semantics.AccessibilityBridge.SemanticsBox;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import nativekit.ffi.NativeKitWindowConstants;
import std.Hashing;

/**
 * The accessibility tree as NativeKit holds it, kept between frames and changed where a frame changed it (ADR 0011,
 * stage 5): the records sent, each projected node's children in order, and what the frame's comparisons and layout
 * marks said changed since the last update.
 *
 * A record's bounds are relative to its parent node (ADR 0010, section 4), so a scroll changes the scrolled content's
 * record alone, and its order among its siblings is a key NativeKit only compares, so a node coming or going leaves
 * the others theirs. An update then visits what changed, as the layout encoder does:
 *
 * - a parent whose children changed has its children visited, not their subtrees: the new ones are projected and put
 *   in place between their neighbours, the kept ones stay;
 * - a node that left the tree goes with its subtree;
 * - a node whose semantics or layout inputs changed has its record made again, and its subtree projected afresh when
 *   what it passes on changed or it starts or stops being projected;
 * - a node a solve placed has its record, or the records of the first projected nodes below it, made again.
 *
 * Retention verification compares the records with a full projection after every update, and their bounds, resolved as
 * NativeKit resolves them, with the clipped bounds layout gives.
 */
internal class AccessibilityProjection {
	/** Node flags: bounds relative to the parent node. */
	public static inline final RelativeBounds:Int = 1;

	/** Node flags: it and its relative descendants clipped at its clip's left and right edges. */
	public static inline final ClipsHorizontally:Int = 2;

	/** Node flags: it and its relative descendants clipped at its clip's top and bottom edges. */
	public static inline final ClipsVertically:Int = 4;

	static final NoClip:Rect = Rect(0.0, 0.0, 0.0, 0.0);

	/** The parent id of a top-level node. */
	static inline final Top:Int = NativeKitWindowConstants.NK_ACCESSIBILITY_ROOT;

	/** The owner of a node outside the projected tree, as below a focus trap's root. */
	static inline final Outside:Int = -1;

	/** The key of a node new under its parent, before `orderSiblings` gives it one. */
	static inline final UnorderedKey:Int = OrderKeys.Unordered;

	/** Keys stay below this (`OrderKeys`). */
	static inline final KeyLimit:Int = OrderKeys.Limit;

	/** What a scroll viewport without semantics of its own is projected as. */
	static final scrollAreaSemantics:Null<Semantics> = Semantics(AccessibilityRole.ScrollArea);
	static final ScrollAreaBox:SemanticsBox = SemanticsBox.of(Semantics(AccessibilityRole.ScrollArea));

	/** What scrolled content, or another clip without semantics of its own, is projected as. */
	static final groupSemantics:Null<Semantics> = Semantics(AccessibilityRole.Group);
	static final GroupBox:SemanticsBox = SemanticsBox.of(Semantics(AccessibilityRole.Group));

	static inline final SEMANTICS_SET_MASK = 127;
	static inline final CLIP_SET_MASK = 63;

	/** The records NativeKit holds, by id. */
	public final records:IntNodeMap<AccessibilitySnapshotNode> = IntNodeMap(64);
	final semanticsCache:Array<Null<SemanticsBox>> = [for (_ in 0...256) null];
	final clipCache:Array<Null<AccessibilitySnapshotClip>> = [for (_ in 0...128) null];

	/** Each projected node's projected children in order, the top level's under `Top`; none for a leaf. */
	final childrenOf:IntNodeMap<Array<Int>> = IntNodeMap(128);

	/** The records given surface-local bounds, which a placement anywhere above them can move. */
	final surfaceLocalIds:IdSet = IdSet(64);

	/** Nodes whose semantics, or what their subtree inherits from them, changed since the last update. */
	final deepIds:IdSet = IdSet(64);

	/** Nodes whose children changed since the last update. */
	final childrenChangedIds:IdSet = IdSet(64);

	/** Nodes the comparisons visited since the last update, without a semantic change of their own. */
	final visitedIds:IdSet = IdSet(64);

	/** Records whose semantics read their value or range from a source, which can change while the node does not. */
	final liveIds:IdSet = IdSet(64);

	/** Nodes that left the tree since the last update, as the comparisons found. */
	final removedIds:IdSet = IdSet(64);

	/** Nodes a solve placed since the last update. */
	final placedIds:IdSet = IdSet(64);

	/** Whether a solve placed anything since the last update, which can move every surface-local record. */
	var placementsNoted:Bool = false;

	/** Whether the next update projects everything. */
	var everything:Bool = true;
	var deferredFullResync:Bool = false;
	var liveRegionDirty:Bool = false;
	var focusedTouched:Bool = false;

	var root:Null<RenderNode> = null;
	var semanticRoot:Null<RenderNode> = null;
	var focusedValue:Int = Outside;
	var focused:Null<NodeId> = null;
	var nodesById:IntNodeMap<RenderNode> = IntNodeMap(16);

	/** The update being made, which `seenAt` and `derivedAt` compare against. */
	var stamp:Int = 0;

	/** The nodes this update projected, with its stamp. */
	final seenAt:IntIndex = IntIndex(128);

	/** The nodes whose records were freshly computed this update, with its stamp. */
	final refreshedAt:IntIndex = IntIndex(128);

	/** The regions this update walked, with its stamp. */
	final derivedAt:IntIndex = IntIndex(128);

	/** The ids of the update's new and changed records. */
	final changedIds:IdSet = IdSet(64);

	/** The ids of the persistent sets one update walks while it changes them. */
	final walked:Array<Int> = [];

	/** The ids a region walk found, against which the ids it no longer holds are told apart. */
	final found:IdSet = IdSet(64);

	/** Reusable scratch set for sibling diffing and subtree removal. */
	final scratchIds:IdSet = IdSet(64);

	/** Top-most previous-tree roots actually emitted to NativeKit in `removed`. */
	final removedRootIds:IdSet = IdSet(64);

	/** Records newly created during this update (absent from NativeKit before this update). */
	final createdIds:IdSet = IdSet(64);

	/** Pre-update `parentId` for every pre-existing record whose `parentId` changed during this update. */
	final oldParentOf:IntIndex = IntIndex(64);

	/** Pre-existing records whose `parentId` changed during this update. */
	final reparentedIds:Array<Int> = [];

	/** Depths by id, for one ordering of the changed records. */
	final depths:IntIndex = IntIndex(128);

	final byDepth:(AccessibilitySnapshotNode, AccessibilitySnapshotNode) -> Int;

	/** The ids the update removes: the roots of the subtrees that went. */
	public final removed:Array<Int> = [];

	/** Nodes a walked region no longer holds, which go unless the update found them elsewhere. */
	final dropped:Array<Int> = [];
	final removeScratch:Array<Int> = [];
	final uniqueScratch:Array<Int> = [];
	final emptySynthesized:Array<Int> = [];

	/** The records one walk made, parent first. */
	final scratch:Array<AccessibilitySnapshotNode> = [];

	/** The positions in `scratch` of projected nodes whose order keys are not given yet, by parent, as a stack. */
	final siblings:Array<Int> = [];
	// Ordering finishes before the next parent closes. Only the assigned keys escape.
	final orderKeys:Array<Int> = [];

	/** The root and semantic root currently referenced by this projection. */
	internal inline function currentRoot():Null<RenderNode> return root;
	internal inline function currentSemanticRoot():Null<RenderNode> return semanticRoot;

	/** An empty projection; its first update projects everything. */
	public function new() {
		byDepth = (a, b) -> depthOf(a.id) - depthOf(b.id);
	}

	inline function noteFocusOrLive(id:Int, ?node:RenderNode):Void {
		if (focusedValue != Outside && id == focusedValue) focusedTouched = true;
		if (!liveRegionDirty) {
			if (node != null && node.semantics != null && isLiveRole(node.semantics.role)) {
				liveRegionDirty = true;
			}
			else {
				var kept = records.get(id);
				if (kept != null && isLiveRole(kept.role)) liveRegionDirty = true;
			}
		}
	}

	/** Notes that `node`'s semantics, or what it passes to its subtree, changed. */
	public function noteChanged(node:RenderNode):Void {
		var id = node.id.value;
		noteFocusOrLive(id, node);
		if (deferredFullResync) return;
		deepIds.add(id);
	}

	/**
	 * Notes what the layout marks under `node` hold, before a publish clears them: children changed, inputs changed and
	 * placements.
	 */
	public function noteMarks(node:RenderNode):Void {
		var deferred = deferredFullResync;
		if (deferred && focusedTouched && liveRegionDirty) return;
		var marks = node.marks;
		var id = node.nodeId;
		if (!deferred && marks & RenderNode.ChildrenChanged != 0) childrenChangedIds.add(id);
		// Its layout inputs hold whether it is shown, what it clips, how it is positioned and transformed, all of which
		// the projection reads, for it and its subtree.
		if (marks & RenderNode.InputsChanged != 0) {
			noteFocusOrLive(id, node);
			if (!deferred) deepIds.add(id);
		}
		// A placer, or a text range a truncation cuts out, can hide what it places, and its subtree with it: such a
		// placement is a change like a semantic one.
		if (marks & RenderNode.PlacementChanged != 0) {
			if (!deferred) placementsNoted = true;
			if (focusedValue != Outside && id == focusedValue) {
				var kept = records.get(id);
				// A focused scrollbar thumb moves on every drag frame; let its placement coalesce with the scroll window.
				if (kept == null || kept.role != AccessibilityRole.Slider) focusedTouched = true;
			}
			if (!deferred) {
				if (node.placer != null || node.hasTextRange()) deepIds.add(id);
				else placedIds.add(id);
			}
		}
		if (marks & (RenderNode.ChangedBelow | RenderNode.PlacedBelow) != 0) {
			for (child in node.children) noteMarks(child);
		}
	}

	/** Notes that the comparison visited `node`: its record, if it has one, is made again. */
	public function noteVisited(node:RenderNode):Void {
		var id = node.id.value;
		noteFocusOrLive(id, node);
		if (deferredFullResync || !records.exists(id)) return;
		visitedIds.add(id);
	}

	/** Notes that the node `id` left the tree: its record goes, with its subtree's. */
	public function noteRemoved(id:Int):Void {
		noteFocusOrLive(id);
		if (deferredFullResync) return;
		removedIds.add(id);
	}

	static inline function isLiveRole(role:AccessibilityRole):Bool
		return role == AccessibilityRole.Status || role == AccessibilityRole.Alert;

	/** Whether this incremental update only affects off-focus, non-live-region nodes and can safely coalesce across scroll frames. */
	public function canDefer(root:Null<RenderNode>, focused:Null<NodeId>, trap:Null<RenderNode>):Bool {
		if (everything || liveRegionDirty || focusedTouched) return false;
		var nextSemanticRoot = trap ?? root;
		if (idOf(root) != idOf(this.root) || idOf(nextSemanticRoot) != idOf(this.semanticRoot)) return false;
		var nextFocused = focused == null ? Outside : focused.value;
		if (nextFocused != this.focusedValue) return false;
		if (!deferredFullResync
			&& deepIds.count() + childrenChangedIds.count() + placedIds.count() + removedIds.count()
			+ visitedIds.count() > 256) {
			deferredFullResync = true;
			deepIds.clear();
			childrenChangedIds.clear();
			placedIds.clear();
			visitedIds.clear();
			removedIds.clear();
		}
		return true;
	}

	/**
	 * Brings the records in line with the tree under `root`, whose semantic root is `trap` when a focus trap holds
	 * focus, and leaves in `changed` and `removed` what NativeKit has to be told.
	 */
	public function update(root:Null<RenderNode>, focused:Null<NodeId>, trap:Null<RenderNode>,
			nodesById:IntNodeMap<RenderNode>):Void {
		if (deferredFullResync) {
			everything = true;
			deferredFullResync = false;
		}
		stamp++;
		seenAt.clear();
		refreshedAt.clear();
		derivedAt.clear();
		changedIds.clear();
		createdIds.clear();
		oldParentOf.clear();
		reparentedIds.truncate(0);
		emptySynthesized.truncate(0);
		removed.truncate(0);
		dropped.truncate(0);
		this.nodesById = nodesById;
		var semanticRoot = trap ?? root;
		var focusedValue = focused == null ? Outside : focused.value;
		var previousFocus = this.focusedValue;
		this.focused = focused;
		this.focusedValue = focusedValue;
		// Kept by id, as the comparison and the marks say what changed by id: a tree built again with the same ids
		// (as retention verification builds it) updates like any other.
		var sameRoots = !everything && idOf(root) == idOf(this.root) && idOf(semanticRoot) == idOf(this.semanticRoot);
		this.root = root;
		this.semanticRoot = semanticRoot;
		if (!sameRoots || (semanticRoot != null && semanticRoot != root && hasAncestorIn(semanticRoot, deepIds))) {
			projectAll();
		} else {
			for (index in 0...childrenChangedIds.count()) {
				var node = nodesById.get(childrenChangedIds.at(index));
				if (node != null) childrenChanged(node);
			}
			for (index in 0...deepIds.count()) {
				var id = deepIds.at(index);
				var node = nodesById.get(id);
				if (node == null) continue;
				var kept = records.get(id);
				if (kept != null && node.isDrawn() && semanticsOf(node) != null && ownerOf(node) == kept.parentId) {
					// Still projected where it was: its record is made again, and its subtree only when what the
					// subtree takes from it changed.
					refresh(node);
					var now = records.get(id);
					if (now != null && passedOn(now) != passedOn(kept)) projectBelow(node);
					else refreshFloatsClippedChildren(node);
				} else {
					rederiveWithin(node, true);
				}
			}
			drainEmptySynthesized();
			for (index in 0...placedIds.count()) {
				var id = placedIds.at(index);
				var node = nodesById.get(id);
				if (node == null) continue;
				if (records.exists(id)) {
					if (refreshedAt.get(id) != stamp) refresh(node);
					refreshFloatsClippedChildren(node);
				} else {
					refreshBelow(node);
				}
			}
			if (placementsNoted && semanticRoot != null && semanticRoot != root) {
				var trapId = semanticRoot.id.value;
				if (records.exists(trapId) && refreshedAt.get(trapId) != stamp) refresh(semanticRoot);
			}
			for (index in 0...visitedIds.count()) {
				var id = visitedIds.at(index);
				if (refreshedAt.get(id) != stamp) refreshKept(id);
			}
			// A refresh can add a record to these sets or take it out, so they are walked as they were.
			liveIds.copyTo(walked);
			for (id in walked) {
				if (refreshedAt.get(id) != stamp) refreshKept(id);
			}
			if (placementsNoted) {
				surfaceLocalIds.copyTo(walked);
				for (id in walked) {
					if (refreshedAt.get(id) == stamp) continue;
					var node = nodesById.get(id);
					if (node != null) refresh(node);
				}
			}
			if (previousFocus != focusedValue) {
				if (refreshedAt.get(previousFocus) != stamp) {
					var before = nodesById.get(previousFocus);
					if (before != null) refresh(before);
				}
				if (refreshedAt.get(focusedValue) != stamp) {
					var after = nodesById.get(focusedValue);
					if (after != null) refresh(after);
				}
			}
			drainEmptySynthesized();
			for (index in 0...removedIds.count()) {
				var id = removedIds.at(index);
				if (records.exists(id) && seenAt.get(id) != stamp && !nodesById.exists(id)) dropped.push(id);
			}
			if (dropped.length > 0) {
				removeScratch.truncate(0);
				for (id in dropped) {
					if (seenAt.get(id) != stamp && records.exists(id)) removeScratch.push(id);
				}
				removeAll(removeScratch);
			}
		}
		deepIds.clear();
		childrenChangedIds.clear();
		removedIds.clear();
		visitedIds.clear();
		placedIds.clear();
		placementsNoted = false;
		liveRegionDirty = false;
		focusedTouched = false;
		everything = false;
	}

	/** Makes the range `from` to `to` of `list` `count` long, moving what follows it; the range's values are left to set. */
	static function resizeRange(list:Array<Int>, from:Int, to:Int, count:Int):Void {
		var shift = count - (to - from), length = list.length;
		if (shift > 0) {
			list.resize(length + shift);
			var index = length;
			while (index-- > to) list[index + shift] = list[index];
		} else if (shift < 0) {
			for (index in to...length) list[index + shift] = list[index];
			list.resize(length + shift);
		}
	}

	static function idOf(node:Null<RenderNode>):Int return node == null ? Outside : node.id.value;

	/**
	 * Replaces the contents of `output` with the records in an order NativeKit can apply, each after its parent: every
	 * record with `all`, else those the last update made new or changed.
	 */
	public function parentFirst(all:Bool, output:Array<AccessibilitySnapshotNode>):Void {
		output.truncate(0);
		if (all) {
			appendSubtree(Top, output);
			return;
		}
		for (index in 0...changedIds.count()) {
			var record = records.get(changedIds.at(index));
			if (record != null) output.push(record);
		}
		if (output.length > 1) {
			depths.clear();
			output.sort(byDepth);
		}
	}

	/** How many records the last update made new or changed. */
	public function changedCount():Int return changedIds.count();

	/** The focus NativeKit is given: the focused node when it is projected and enabled, else none. */
	public function focusTarget():Int {
		var record = records.get(focusedValue);
		return record == null || record.states.contains(AccessibilityState.Disabled) ? Top : focusedValue;
	}

	/**
	 * How the records differ from projecting everything afresh, or null when they agree: the same records but for
	 * their order keys, and the same order under each parent. Retention verification's check of the updates.
	 */
	public function differenceFromFull():Null<String> {
		var full = AccessibilityProjection();
		full.update(root, focused, semanticRoot == root ? null : semanticRoot, nodesById);
		var diff:Null<String> = null;
		full.records.forEach((id, record) -> {
			if (diff != null) return;
			var kept = records.get(id);
			if (kept == null) {
				diff = "accessibility node " + id + " is missing from the kept tree";
				return;
			}
			if (!kept.sameExceptChildIndex(record)) {
				diff = "accessibility node " + id + " differs from a full projection: " + kept.describe() + ", afresh "
					+ record.describe();
			}
		});
		if (diff != null) return diff;
		records.forEach((id, record) -> {
			if (diff == null && !full.records.exists(id))
				diff = "accessibility node " + id + " is kept but no longer projected: " + record.describe();
		});
		if (diff != null) return diff;
		for (id in childrenOf.keys()) {
			if (!full.childrenOf.exists(id)) {
				return "accessibility node " + id
					+ " keeps children a full projection has not";
			}
		}
		var mismatch:Null<String> = null;
		full.childrenOf.forEach((id, children) -> {
			if (mismatch != null) return;
			var kept = childrenOf.get(id);
			if (kept == null || kept.join(",") != children.join(",")) {
				mismatch = "accessibility node " + id + "'s children are " + (kept == null ? "none" : kept.join(","))
					+ ", a full projection's " + children.join(",");
			}
		});
		return mismatch;
	}

	/**
	 * How the bounds NativeKit resolves from what was sent differ from the clipped bounds layout gives each projected
	 * node, or null when they agree: a check of the relative encoding for retention verification. NativeKit's rule
	 * (`accessibility_bounds` in core/accessibility_tree.hpp) is applied here, then the viewport's clip, which the window
	 * applies on the platform side.
	 */
	public function differenceFromLayout(nodesById:IntNodeMap<RenderNode>, viewportWidth:Float,
			viewportHeight:Float):Null<String> {
		var diff:Null<String> = null;
		records.forEach((id, record) -> {
			if (diff != null) return;
			var node = nodesById.get(id);
			if (node == null) {
				diff = "accessibility node " + id + " is not in the tree";
				return;
			}
			var expected = node.clippedViewportBounds();
			var resolved = resolvedBounds(record, records);
			var left = resolved.x.max(0.0), top = resolved.y.max(0.0);
			var right = (resolved.x + resolved.width).min(viewportWidth);
			var bottom = (resolved.y + resolved.height).min(viewportHeight);
			var width = (right - left).max(0.0), height = (bottom - top).max(0.0);
			var bothEmpty = (width <= 0.0 || height <= 0.0) && (expected.width <= 0.0 || expected.height <= 0.0);
			if (!bothEmpty && ((left - expected.x).abs() > 0.01 || (top - expected.y).abs() > 0.01
				|| (width - expected.width).abs() > 0.01 || (height - expected.height).abs() > 0.01)) {
				diff = "accessibility node " + id + " resolves to " + left + "," + top + " " + width + "x" + height
					+ ", layout clips it to " + expected.x + "," + expected.y + " " + expected.width + "x"
					+ expected.height;
			}
		});
		return diff;
	}

	/** Where NativeKit places `record` on the surface, as `accessibility_bounds` resolves it: clipped by its own clip and by each ancestor's it is relative through. */
	static function resolvedBounds(record:AccessibilitySnapshotNode,
			records:IntNodeMap<AccessibilitySnapshotNode>):Rect {
		var space = spaceOf(record, records);
		var spaceX = space.x, spaceY = space.y;
		var left = Float.NEGATIVE_INFINITY, top = Float.NEGATIVE_INFINITY;
		var right = Float.POSITIVE_INFINITY, bottom = Float.POSITIVE_INFINITY;
		// Its own clip, then each ancestor's it is relative through.
		var at = record;
		var origin = space;
		while (true) {
			if (at.flags & ClipsHorizontally != 0) {
				left = left.max(origin.x + at.bounds.x + at.clip.x);
				right = right.min(origin.x + at.bounds.x + at.clip.x + at.clip.width);
			}
			if (at.flags & ClipsVertically != 0) {
				top = top.max(origin.y + at.bounds.y + at.clip.y);
				bottom = bottom.min(origin.y + at.bounds.y + at.clip.y + at.clip.height);
			}
			if (at.flags & RelativeBounds == 0) break;
			var parent = records.get(at.parentId);
			if (parent == null) break;
			at = parent;
			origin = spaceOf(at, records);
		}
		var x = (spaceX + record.bounds.x).max(left), y = (spaceY + record.bounds.y).max(top);
		return Rect(x, y, ((spaceX + record.bounds.x + record.bounds.width).min(right) - x).max(0.0),
			((spaceY + record.bounds.y + record.bounds.height).min(bottom) - y).max(0.0));
	}

	/** The surface-local origin of the space `record`'s bounds are given in. */
	static function spaceOf(record:AccessibilitySnapshotNode, records:IntNodeMap<AccessibilitySnapshotNode>):Point {
		var x = 0.0, y = 0.0;
		var at = record;
		while (at.flags & RelativeBounds != 0) {
			var parent = records.get(at.parentId);
			if (parent == null) break;
			at = parent;
			x += at.bounds.x;
			y += at.bounds.y;
		}
		return Point(x, y);
	}

	/** Projects everything under the semantic root, keeping the records that are the same. */
	function projectAll():Void {
		scratch.truncate(0);
		siblings.truncate(0);
		if (semanticRoot != null) {
			projectNode(semanticRoot, Top, 0.0, 0.0, true, semanticRoot != root && ancestorTransformed(semanticRoot),
				true);
		}
		closeParent(Top, 0);
		commit();
		removeScratch.truncate(0);
		for (id in records.keys()) {
			if (seenAt.get(id) != stamp) removeScratch.push(id);
		}
		removeAll(removeScratch);
	}

	/**
	 * Takes in a change of `node`'s children, as the layout encoder does: its children are visited, not their subtrees.
	 * A child holding projected nodes kept under the owner stays where it is; contiguous runs of children holding none
	 * are projected together and placed in one range among their neighbours; the subtrees that went are removed apart
	 * (`removedIds`). Kept children found out of order, as a reorder leaves them, have the owner's region walked whole.
	 */
	function childrenChanged(node:RenderNode):Void {
		var id = node.id.value;
		var ownerId = records.exists(id) ? id : ownerOf(node);
		if (ownerId == Outside || derivedAt.get(ownerId) == stamp) return;
		var children = node.children;
		var hasKept = false;
		for (child in children) {
			if (edgeOf(child, ownerId, 1) != Outside) {
				hasKept = true;
				break;
			}
		}
		if (!hasKept) {
			if (ownerId == id) rederive(ownerId);
			else rederiveWithin(node, false);
			return;
		}
		var last = UnorderedKey;
		var i = 0;
		while (i < children.length) {
			var first = edgeOf(children[i], ownerId, 1);
			if (first == Outside) {
				var j = i + 1;
				var nextFirst = Outside;
				while (j < children.length) {
					nextFirst = edgeOf(children[j], ownerId, 1);
					if (nextFirst != Outside) break;
					j++;
				}
				var low = last;
				if (low == UnorderedKey) {
					var before = neighbour(children[i], ownerId, -1);
					if (before != Outside) low = keyOf(before);
				}
				var high = KeyLimit;
				if (nextFirst != Outside) {
					var nextKey = keyOf(nextFirst);
					if (nextKey <= low) {
						rederive(ownerId);
						return;
					}
					high = nextKey;
				} else {
					var after = neighbour(children[j - 1], ownerId, 1);
					if (after != Outside) high = keyOf(after);
				}
				if (!rederiveSlice(children, i, j, node, ownerId, low, high, false)) return;
				// Advance `last` to the last key inserted by this run so subsequent runs stay ordered.
				var k = j - 1;
				while (k >= i) {
					var insertedLast = edgeOf(children[k], ownerId, -1);
					if (insertedLast != Outside) {
						last = keyOf(insertedLast);
						break;
					}
					k--;
				}
				i = j;
				continue;
			}
			if (keyOf(first) <= last) {
				rederive(ownerId);
				return;
			}
			last = keyOf(edgeOf(children[i], ownerId, -1));
			i++;
		}
	}

	/**
	 * Walks again the part of its owner's region `node` holds (it and what is below it, down to projected nodes), and
	 * puts what it finds in the place its projected nodes held among the owner's children: between the kept projected
	 * nodes either side of it in tree order, whose keys bound the range. The rest of the owner's children are not
	 * visited, so a change costs what lies under the node that changed, not the owner's whole region. With `deep`, all
	 * of it is projected afresh. Without room for the keys, the owner's region is walked whole.
	 */
	function rederiveWithin(node:RenderNode, deep:Bool):Void {
		var ownerId = ownerOf(node);
		if (ownerId == Outside || derivedAt.get(ownerId) == stamp) return;
		if (node == semanticRoot) {
			rederive(Top);
			return;
		}
		var before = neighbour(node, ownerId, -1), after = neighbour(node, ownerId, 1);
		var low = before == Outside ? UnorderedKey : keyOf(before);
		var high = after == Outside ? KeyLimit : keyOf(after);
		rederiveSlice(null, 0, 0, node, ownerId, low, high, deep);
	}

	/** Projects either a single `node` (`run == null`) or `run[start...end]` (children of `parentNode`) into `ownerId` between `low` and `high`. */
	function rederiveSlice(run:Null<Array<RenderNode>>, start:Int, end:Int, anchor:RenderNode, ownerId:Int,
			low:Int, high:Int, deep:Bool):Bool {
		var originX = 0.0, originY = 0.0, enabled = true, surfaceLocal = false;
		var ownerNode = ownerId == Top ? null : nodesById.get(ownerId);
		if (ownerId != Top) {
			var record = records.get(ownerId);
			if (ownerNode == null || record == null) return false;
			var origin = ownerNode.viewportBounds();
			originX = origin.x;
			originY = origin.y;
			enabled = !record.states.contains(AccessibilityState.Disabled);
			surfaceLocal = record.flags & RelativeBounds == 0;
		} else if (semanticRoot != null && semanticRoot != root && ancestorTransformed(semanticRoot)) {
			surfaceLocal = true;
		}
		var at = run == null ? anchor.parent : anchor;
		while (at != null && at != ownerNode) {
			enabled = enabled && ownEnabled(at);
			surfaceLocal = surfaceLocal || escapes(at);
			if (at == semanticRoot) break;
			at = at.parent;
		}
		scratch.truncate(0);
		siblings.truncate(0);
		if (run == null) projectNode(anchor, ownerId, originX, originY, enabled, surfaceLocal, deep);
		else for (index in start...end) projectNode(run[index], ownerId, originX, originY, enabled, surfaceLocal, deep);
		var list = childrenOf.get(ownerId);
		if (list == null) list = [];
		// A node found here that the owner holds elsewhere moved within the region: its old place goes first.
		for (position in siblings) {
			var id = scratch[position].id;
			var kept = records.get(id);
			if (kept != null && kept.parentId == ownerId && (kept.childIndex <= low || kept.childIndex >= high)) {
				var index = indexOfKey(list, kept.childIndex);
				if (index >= 0 && list[index] == id) resizeRange(list, index, index + 1, 0);
			}
		}
		if (!orderSiblings(scratch, siblings, 0, low, high)) {
			siblings.truncate(0);
			scratch.truncate(0);
			rederive(ownerId);
			return false;
		}
		var from = firstAbove(list, low), to = firstAbove(list, high - 1);
		found.clear();
		for (position in siblings) found.add(scratch[position].id);
		for (index in from...to) {
			if (!found.has(list[index])) noteDropped(ownerId, list[index]);
		}
		resizeRange(list, from, to, siblings.length);
		for (offset in 0...siblings.length) list[from + offset] = scratch[siblings[offset]].id;
		if (list.length == 0) childrenOf.remove(ownerId);
		else childrenOf.set(ownerId, list);
		siblings.truncate(0);
		commit();
		if (ownerId != Top && !childrenOf.exists(ownerId)) emptySynthesized.push(ownerId);
		return true;
	}

	function drainEmptySynthesized():Void {
		while (emptySynthesized.length > 0) {
			var ownerId = emptySynthesized.pop();
			if (ownerId != null) dropEmptySynthesized(ownerId);
		}
	}

	function dropEmptySynthesized(ownerId:Int):Void {
		if (ownerId == Top || !records.exists(ownerId) || childrenOf.exists(ownerId)) return;
		var ownerNode = nodesById.get(ownerId);
		if (ownerNode != null && ownerNode.semantics == null) {
			dropped.push(ownerId);
			seenAt.set(ownerId, 0);
			var grandOwner = ownerOf(ownerNode);
			if (grandOwner != Outside) {
				var record = records.get(ownerId);
				var list = childrenOf.get(grandOwner);
				var stillListed = record != null && list != null && record.parentId == grandOwner && {
					var index = indexOfKey(list, record.childIndex);
					index >= 0 && list[index] == ownerId;
				};
				if (stillListed) {
					derivedAt.set(grandOwner, 0);
					rederive(grandOwner);
				}
			}
		}
	}

	/**
	 * The nearest projected node the owner `ownerId` holds before (`step` -1) or after (1) `node` in tree order, not
	 * below it; `Outside` when none is. Its key bounds `node`'s part of the owner's children.
	 */
	function neighbour(node:RenderNode, ownerId:Int, step:Int):Int {
		var at = node;
		while (at != semanticRoot) {
			var parent = at.parent;
			if (parent == null) return Outside;
			var children = parent.children;
			var index = children.indexOf(at) + step;
			while (index >= 0 && index < children.length) {
				var found = edgeOf(children[index], ownerId, step);
				if (found != Outside) return found;
				index += step;
			}
			if (parent.id.value == ownerId) return Outside;
			at = parent;
		}
		return Outside;
	}

	/** The first (`step` 1) or last (-1) projected node the owner `ownerId` holds in `node`'s subtree, else `Outside`. */
	function edgeOf(node:RenderNode, ownerId:Int, step:Int):Int {
		var id = node.id.value;
		var record = records.get(id);
		if (record != null) return record.parentId == ownerId ? id : Outside;
		var children = node.children;
		var index = step > 0 ? 0 : children.length - 1;
		while (index >= 0 && index < children.length) {
			var found = edgeOf(children[index], ownerId, step);
			if (found != Outside) return found;
			index += step;
		}
		return Outside;
	}

	function keyOf(id:Int):Int {
		var record = records.get(id);
		return record == null ? UnorderedKey : record.childIndex;
	}

	/** The position of the first id in `list`, ordered by key, whose key is above `key`. */
	function firstAbove(list:Array<Int>, key:Int):Int {
		var bottom = 0, top = list.length;
		while (bottom < top) {
			var middle = (bottom + top) >> 1;
			if (keyOf(list[middle]) <= key) bottom = middle + 1;
			else top = middle;
		}
		return bottom;
	}

	/** The position in `list`, ordered by key, of the id with key `key`, else -1. */
	function indexOfKey(list:Array<Int>, key:Int):Int {
		var index = firstAbove(list, key - 1);
		return index < list.length && keyOf(list[index]) == key ? index : -1;
	}

	/** Projects the subtree of the projected node `node` afresh, its own record kept. */
	function projectBelow(node:RenderNode):Void {
		var id = node.id.value;
		var record = records.get(id);
		if (record == null) return;
		scratch.truncate(0);
		siblings.truncate(0);
		var world = node.viewportBounds();
		var enabled = !record.states.contains(AccessibilityState.Disabled);
		var surfaceLocal = record.flags & RelativeBounds == 0;
		for (child in node.children) projectNode(child, id, world.x, world.y, enabled, surfaceLocal, true);
		closeParent(id, 0);
		commit();
		if (id != Top && !childrenOf.exists(id)) emptySynthesized.push(id);
	}

	/** Walks again the region of the projected node `ownerId` (`Top` for the top level), once an update. */
	function rederive(ownerId:Int):Void {
		if (ownerId == Outside || derivedAt.get(ownerId) == stamp) return;
		derivedAt.set(ownerId, stamp);
		scratch.truncate(0);
		siblings.truncate(0);
		if (ownerId == Top) {
			if (semanticRoot != null) {
				projectNode(semanticRoot, Top, 0.0, 0.0, true,
					semanticRoot != root && ancestorTransformed(semanticRoot), false);
			}
		} else {
			var owner = nodesById.get(ownerId), record = records.get(ownerId);
			if (owner == null || record == null) return;
			var world = owner.viewportBounds();
			var enabled = !record.states.contains(AccessibilityState.Disabled);
			var surfaceLocal = record.flags & RelativeBounds == 0;
			for (child in owner.children) projectNode(child, ownerId, world.x, world.y, enabled, surfaceLocal, false);
		}
		closeParent(ownerId, 0);
		commit();
		// A scroll or clip projected for its content goes when its content does.
		if (ownerId != Top && !childrenOf.exists(ownerId)) emptySynthesized.push(ownerId);
	}

	/**
	 * Projects `node` and what is below it under the projected node `parent`, whose top-left corner in viewport
	 * coordinates is `originX`, `originY`, into `scratch`. A node a scroll or clip without semantics holds content under
	 * becomes a node itself (a scroll area, or a group), as its scroll or clip has to be one for the bounds below it to
	 * be relative to it. Below a transform other than a translation, or from a node that escapes its parent's clip,
	 * bounds are surface-local and clipped here, as relative bounds could not say where it is.
	 *
	 * With `full` false, a projected node reached that is kept under the same parent and did not change keeps its
	 * subtree: its record alone is made again.
	 */
	function projectNode(node:RenderNode, parent:Int, originX:Float, originY:Float, ancestorsEnabled:Bool,
			surfaceLocal:Bool, full:Bool):Void {
		if (!node.isDrawn()) return;
		var id = node.id.value;
		if (!full && deepIds.has(id)) full = true;
		var kept = records.get(id);
		var key = kept != null && kept.parentId == parent ? kept.childIndex : UnorderedKey;
		if (!full && kept != null && key != UnorderedKey) {
			// Kept where it was: its record and subtree change only through their own changes (inputs, which hold
			// whether it is shown, semantics, placements), which the update makes apart, so it is taken as it is, at the
			// cost of a lookup. A scroll or clip whose content went goes with it.
			if (node.semantics == null && !childrenOf.exists(id)) return;
			siblings.push(scratch.length);
			scratch.push(kept);
			seenAt.set(id, stamp);
			return;
		}
		surfaceLocal = surfaceLocal || escapes(node);
		var enabled = ancestorsEnabled && ownEnabled(node);
		var semantics = semanticsOf(node);
		if (semantics == null) {
			for (child in node.children) projectNode(child, parent, originX, originY, enabled, surfaceLocal, full);
			return;
		}
		var synthesized = node.semantics == null;
		var world = node.viewportBounds();
		var at = scratch.length;
		scratch.push(makeRecord(node, parent, key, world, originX, originY, enabled, surfaceLocal, semantics, kept));
		siblings.push(at);
		seenAt.set(id, stamp);
		refreshedAt.set(id, stamp);
		var start = siblings.length;
		for (child in node.children) projectNode(child, id, world.x, world.y, enabled, surfaceLocal, true);
		closeParent(id, start);
		if (synthesized && scratch.length == at + 1) {
			scratch.pop();
			siblings.pop();
			seenAt.set(id, 0);
			refreshedAt.set(id, 0);
		}
	}

	/** Makes `node`'s record again where its parent and the nodes between say nothing changed: for a placement or focus. */
	function refresh(node:RenderNode):Void {
		var id = node.id.value;
		var kept = records.get(id);
		// One no longer shown goes by the change that hid it (its inputs, or its placer), not here.
		if (kept == null || !node.isDrawn()) return;
		if (node.semantics == null && !childrenOf.exists(id)) return;
		var parentId = kept.parentId;
		var parentNode = parentId == Top ? null : nodesById.get(parentId);
		var parentRecord = parentId == Top ? null : records.get(parentId);
		if (parentId != Top && (parentNode == null || parentRecord == null)) return;
		var enabled = parentRecord == null || !parentRecord.states.contains(AccessibilityState.Disabled);
		var surfaceLocal = parentRecord != null ? parentRecord.flags & RelativeBounds == 0
			: (semanticRoot != null && semanticRoot != root && ancestorTransformed(semanticRoot));
		// The nodes between it and its parent, which pass their state on but are not projected.
		var at = node.parent;
		while (at != null && at != parentNode && node != semanticRoot) {
			enabled = enabled && ownEnabled(at);
			surfaceLocal = surfaceLocal || escapes(at);
			if (at == semanticRoot) break;
			at = at.parent;
		}
		surfaceLocal = surfaceLocal || escapes(node);
		enabled = enabled && ownEnabled(node);
		var originX = 0.0, originY = 0.0;
		if (parentNode != null) {
			var origin = parentNode.viewportBounds();
			originX = origin.x;
			originY = origin.y;
		}
		var semantics = semanticsOf(node);
		if (semantics == null) return;
		// A scroll or clip projected for its content goes with it: one whose content went this update is dropped, and
		// a placement of it (an emptied column shrinks) must not keep it.
		if (node.semantics == null && !childrenOf.exists(id)) return;
		var record = makeRecord(node, parentId, kept.childIndex, node.viewportBounds(), originX, originY, enabled,
			surfaceLocal, semantics, kept);
		refreshedAt.set(id, stamp);
		keep(record);
	}

	/** Makes the record of `id` again, if it has one, its subtree too when what it passes on changed. */
	function refreshKept(id:Int):Void {
		var kept = records.get(id);
		var node = nodesById.get(id);
		if (kept == null || node == null) return;
		refresh(node);
		var now = records.get(id);
		if (now != null && passedOn(now) != passedOn(kept)) projectBelow(node);
	}

	/** Makes again the records of the first projected nodes below `node`, which a placement of `node` moved. */
	function refreshBelow(node:RenderNode):Void {
		var id = node.id.value;
		if (refreshedAt.get(id) == stamp) return;
		refreshedAt.set(id, stamp);
		for (child in node.children) {
			var childId = child.id.value;
			if (records.exists(childId)) {
				if (refreshedAt.get(childId) != stamp) refresh(child);
			} else {
				refreshBelow(child);
			}
		}
	}

	/**
	 * A floating child clipped to `node` derives its clip from `node.viewportBounds()`, so resizing or moving `node`
	 * must also refresh any such child even if the child itself did not move.
	 */
	function refreshFloatsClippedChildren(node:RenderNode):Void {
		for (child in node.children) {
			var childId = child.id.value;
			if (floatsClipped(child) && records.exists(childId) && refreshedAt.get(childId) != stamp)
				refresh(child);
		}
	}

	/** The record of `node` with these values: `kept` when it would make that again. */
	function makeRecord(node:RenderNode, parent:Int, key:Int, world:Rect, originX:Float, originY:Float, enabled:Bool,
			surfaceLocal:Bool, semantics:Null<Semantics>,
			kept:Null<AccessibilitySnapshotNode>):AccessibilitySnapshotNode {
		var style = node.storedStyle;
		var floats = floatsClipped(node);
		var trapped = node == semanticRoot && semanticRoot != root;
		var inheritedClips = trapped ? ancestorClips(node) : 0;
		var clipsX = floats || style.clipHorizontal || (inheritedClips & ClipsHorizontally != 0);
		var clipsY = floats || style.clipVertical || (inheritedClips & ClipsVertically != 0);
		var clips = (clipsX ? ClipsHorizontally : 0) | (clipsY ? ClipsVertically : 0);
		var sem = semantics ?? AccessibilitySnapshotNode.EmptySemantics;
		var states = sem.states;
		if (node.focusable && enabled)
			states |= AccessibilityState.Focusable;
		if (!enabled) {
			states |= AccessibilityState.Disabled;
			states = states.remove(AccessibilityState.Focusable | AccessibilityState.Focused);
		}
		if (enabled && node.id.value == focusedValue)
			states |= AccessibilityState.Focused;
		var actions = sem.actions;
		if (node.focusable && enabled)
			actions |= AccessibilityAction.Focus;
		if (!enabled)
			actions = AccessibilityAction.empty();
		// Pass each rectangle directly so Wasm can keep its four coordinates unboxed.
		if (surfaceLocal) {
			return recordAt(node, parent, key, states, actions, node.clippedViewportBounds(), clips,
				clips == 0 ? NoClip : clipOf(node, node.clippedViewportBounds(), floats, trapped, clipsX, clipsY),
				semantics, kept);
		}
		return recordAt(node, parent, key, states, actions,
			Rect(world.x - originX, world.y - originY, world.width, world.height), RelativeBounds | clips,
			clips == 0 ? NoClip : clipOf(node, world, floats, trapped, clipsX, clipsY), semantics, kept);
	}

	/**
	 * Whether `node` floats clipped to its parent: layout then clips it and its subtree at its parent's bounds, on both
	 * axes, whether or not the parent is projected.
	 */
	static function floatsClipped(node:RenderNode):Bool {
		var style = node.storedStyle;
		return style.positioning == LayoutPositioning.Absolute && style.clipToParent && node.parent != null;
	}

	/** Whether an ancestor strictly above `node` has a non-translation transform, making `node`'s subtree surface-local. */
	static function ancestorTransformed(node:RenderNode):Bool {
		var at = node.parent;
		while (at != null) {
			var transform = at.storedStyle.transform;
			if (transform.a != 1.0 || transform.b != 0.0 || transform.c != 0.0 || transform.d != 1.0) return true;
			at = at.parent;
		}
		return false;
	}

	/** Whether any ancestor strictly above `node` is present in `set`. */
	static function hasAncestorIn(node:RenderNode, set:IdSet):Bool {
		var at = node.parent;
		while (at != null) {
			if (set.has(at.id.value)) return true;
			at = at.parent;
		}
		return false;
	}

	/** Which axes (`ClipsHorizontally` / `ClipsVertically`) ancestors above `node` clip it on. */
	static function ancestorClips(node:RenderNode):Int {
		var clips = 0;
		var at = node;
		while (at.parent != null) {
			var parent = at.parent;
			if (floatsClipped(at)) {
				clips |= ClipsHorizontally | ClipsVertically;
			} else if (at.storedStyle.positioning == LayoutPositioning.Absolute) {
				break;
			} else {
				var style = parent.storedStyle;
				if (style.clipHorizontal) clips |= ClipsHorizontally;
				if (style.clipVertical) clips |= ClipsVertically;
			}
			at = parent;
		}
		return clips;
	}

	/**
	 * The clip of `node`'s record, relative to `own`, the record's rectangle in the space of its parent's bounds, as
	 * layout clips the node and its subtree: at its parent's bounds when it floats clipped to it, at any clipping
	 * ancestors above `semanticRoot` when it is the focus-trap root, and at its own edges on the axes it clips itself;
	 * on an axis it does not clip, nothing.
	 */
	static function clipOf(node:RenderNode, own:Rect, floats:Bool, trapped:Bool, clipsX:Bool, clipsY:Bool):Rect {
		var style = node.storedStyle;
		var left = Float.NEGATIVE_INFINITY, top = Float.NEGATIVE_INFINITY;
		var right = Float.POSITIVE_INFINITY, bottom = Float.POSITIVE_INFINITY;
		if (trapped) {
			var at = node;
			while (at.parent != null) {
				var parent = at.parent;
				if (floatsClipped(at)) {
					var container = parent.viewportBounds();
					left = left.max(container.x);
					top = top.max(container.y);
					right = right.min(container.x + container.width);
					bottom = bottom.min(container.y + container.height);
				} else if (at.storedStyle.positioning == LayoutPositioning.Absolute) {
					break;
				} else {
					var parentStyle = parent.storedStyle;
					if (parentStyle.clipHorizontal || parentStyle.clipVertical) {
						var container = parent.viewportBounds();
						if (parentStyle.clipHorizontal) {
							left = left.max(container.x);
							right = right.min(container.x + container.width);
						}
						if (parentStyle.clipVertical) {
							top = top.max(container.y);
							bottom = bottom.min(container.y + container.height);
						}
					}
				}
				at = parent;
			}
		} else if (floats && node.parent != null) {
			var container = node.parent.viewportBounds();
			left = container.x;
			top = container.y;
			right = container.x + container.width;
			bottom = container.y + container.height;
		}
		if (style.clipHorizontal) {
			left = left.max(own.x);
			right = right.min(own.x + own.width);
		}
		if (style.clipVertical) {
			top = top.max(own.y);
			bottom = bottom.min(own.y + own.height);
		}
		return Rect(clipsX ? left - own.x : 0.0, clipsY ? top - own.y : 0.0,
			clipsX ? (right - left).max(0.0) : 0.0, clipsY ? (bottom - top).max(0.0) : 0.0);
	}

	function recordAt(node:RenderNode, parent:Int, key:Int, states:AccessibilityState,
			actions:AccessibilityAction, bounds:Rect, flags:Int, clip:Rect, semantics:Null<Semantics>,
			kept:Null<AccessibilitySnapshotNode>):AccessibilitySnapshotNode {
		// Semantics projected for a scroll or clip without its own read nothing.
		var live = node.semantics == null ? null : node.liveSemantics;
		if (kept != null && kept.projects(parent, key, states, actions, bounds, flags, clip, semantics, live))
			return kept;
		var sem = semantics ?? AccessibilitySnapshotNode.EmptySemantics;
		var semBox:SemanticsBox;
		if (kept != null && kept.semanticsBox.value == sem) semBox = kept.semanticsBox;
		else if (sem == ScrollAreaBox.value) semBox = ScrollAreaBox;
		else if (sem == GroupBox.value) semBox = GroupBox;
		else semBox = internSemantics(sem);
		var precomputedClip:Null<AccessibilitySnapshotClip> = null;
		if (live == null && (clip.x != 0.0 || clip.y != 0.0 || clip.width != 0.0 || clip.height != 0.0)) {
			var keptExtra = kept?.extras;
			if (keptExtra != null && !keptExtra.isLive() && std.Equality.equals(keptExtra.clip, clip))
				precomputedClip = keptExtra;
			else
				precomputedClip = internClip(clip);
		}
		return AccessibilitySnapshotNode(node.id.value, parent, key, sem.role, states, actions, bounds, flags,
			clip, null, live, semBox, precomputedClip);
	}

	function internSemantics(value:Semantics):SemanticsBox {
		var hash = SemanticsBox.hashSemantics(value);
		var slot = (hash & SEMANTICS_SET_MASK) << 1;
		var first = semanticsCache[slot];
		if (first != null && first.hash == hash && first.value == value) return first;
		var second = semanticsCache[slot + 1];
		if (second != null && second.hash == hash && second.value == value) {
			semanticsCache[slot] = second;
			semanticsCache[slot + 1] = first;
			return second;
		}
		var made = SemanticsBox(hash, value);
		semanticsCache[slot + 1] = first;
		semanticsCache[slot] = made;
		return made;
	}

	function internClip(clip:Rect):AccessibilitySnapshotClip {
		var hash = Hashing.hash(clip);
		var slot = (hash & CLIP_SET_MASK) << 1;
		var first = clipCache[slot];
		if (first != null && std.Equality.equals(first.clip, clip)) return first;
		var second = clipCache[slot + 1];
		if (second != null && std.Equality.equals(second.clip, clip)) {
			clipCache[slot] = second;
			clipCache[slot + 1] = first;
			return second;
		}
		var made = AccessibilitySnapshotClip(clip);
		clipCache[slot + 1] = first;
		clipCache[slot] = made;
		return made;
	}

	/** The semantics `node` is projected with: its own, a scroll area's or group's for a scroll or clip, or none. */
	function semanticsOf(node:RenderNode):Null<Semantics> {
		var own = node.semantics;
		if (own != null) return own;
		var style = node.storedStyle;
		// One that clips is projected for its content, which NativeKit clips by its record.
		if (!style.clipHorizontal && !style.clipVertical && node.scroll == null && !floatsClipped(node)
			&& !(node == semanticRoot && semanticRoot != root && ancestorClips(node) != 0)) {
			return null;
		}
		for (child in node.children) {
			if (child.scroll != null) return scrollAreaSemantics;
		}
		return groupSemantics;
	}

	/** Whether `node` gives what is below it surface-local bounds: a transform other than a translation, or an escape. */
	static function escapes(node:RenderNode):Bool {
		var style = node.storedStyle;
		var transform = style.transform;
		return transform.a != 1.0 || transform.b != 0.0 || transform.c != 0.0 || transform.d != 1.0
			|| (style.positioning == LayoutPositioning.Absolute && !style.clipToParent);
	}

	/** What `record` passes to its subtree: whether it is disabled, and whether its bounds are relative. */
	static function passedOn(record:AccessibilitySnapshotNode):Int {
		return (record.states.contains(AccessibilityState.Disabled) ? 1 : 0) | ((record.flags & RelativeBounds) << 1);
	}

	/** Whether `node` itself is enabled, by its flag and by its semantics. */
	static function ownEnabled(node:RenderNode):Bool {
		if (!node.enabled) return false;
		var semantics = node.semantics;
		return semantics == null || !semantics.states.contains(AccessibilityState.Disabled);
	}

	/** The projected node whose region holds `node`: `Top` for the top level, `Outside` when it is not projected. */
	function ownerOf(node:RenderNode):Int {
		if (node == semanticRoot) return Top;
		var at = node.parent;
		while (at != null) {
			var id = at.id.value;
			if (records.exists(id)) return id;
			if (at == semanticRoot) return Top;
			at = at.parent;
		}
		return Outside;
	}

	inline function noteDropped(parentId:Int, id:Int):Void {
		dropped.push(id);
		var kept = records.get(id);
		if (kept != null && kept.parentId == parentId) seenAt.set(id, 0);
	}

	/**
	 * Gives order keys to the siblings `siblings` holds from `start`, the projected children of `parentId`, notes the
	 * children it no longer has, and drops them from the stack.
	 */
	function closeParent(parentId:Int, start:Int):Void {
		var previous = childrenOf.get(parentId);
		var count = siblings.length - start;
		if (count == 0) {
			if (previous != null) {
				for (id in previous) noteDropped(parentId, id);
				childrenOf.remove(parentId);
			}
			return;
		}
		orderSiblings(scratch, siblings, start);
		var same = previous != null && previous.length == count;
		if (same && previous != null) {
			for (index in 0...count) {
				if (previous[index] != scratch[siblings[start + index]].id) {
					same = false;
					break;
				}
			}
		}
		if (!same) {
			if (previous != null) {
				scratchIds.clear();
				for (index in start...siblings.length) scratchIds.add(scratch[siblings[index]].id);
				for (id in previous) {
					if (!scratchIds.has(id)) noteDropped(parentId, id);
				}
				previous.resize(count);
				for (offset in 0...count) previous[offset] = scratch[siblings[start + offset]].id;
			} else {
				childrenOf.set(parentId, [for (index in start...siblings.length) scratch[siblings[index]].id]);
			}
		}
		siblings.truncate(start);
	}

	/** Keeps the walk's records, noting those that are new or differ. */
	function commit():Void {
		for (record in scratch) {
			seenAt.set(record.id, stamp);
			keep(record);
		}
		scratch.truncate(0);
	}

	function removeChildFromParent(parentId:Int, childId:Int, childIndex:Int):Bool {
		var list = childrenOf.get(parentId);
		if (list == null) return false;
		var index = indexOfKey(list, childIndex);
		if (index >= 0 && list[index] == childId) {
			resizeRange(list, index, index + 1, 0);
			if (list.length == 0) {
				childrenOf.remove(parentId);
				return true;
			}
		}
		return false;
	}

	function keep(record:AccessibilitySnapshotNode):Void {
		var id = record.id;
		var before = records.get(id);
		if (before == record) return;
		if (before == null) {
			createdIds.add(id);
		} else if (before.parentId != record.parentId) {
			if (!createdIds.has(id) && oldParentOf.get(id) < 0) {
				oldParentOf.set(id, before.parentId);
				reparentedIds.push(id);
			}
			// A node under another parent leaves its old parent's children.
			if (removeChildFromParent(before.parentId, id, before.childIndex) && before.parentId != Top)
				emptySynthesized.push(before.parentId);
		}
		if (before == null || !before.sameAs(record)) changedIds.add(id);
		records.set(id, record);
		if (record.flags & RelativeBounds == 0) surfaceLocalIds.add(id);
		else surfaceLocalIds.remove(id);
		if (record.live != null) liveIds.add(id);
		else liveIds.remove(id);
	}

	/** The parent of `id` in NativeKit's pre-update tree, before `forget` clears old records. */
	function oldParent(id:Int):Int {
		var saved = oldParentOf.get(id);
		if (saved >= 0) return saved;
		var record = records.get(id);
		return record == null ? Outside : record.parentId;
	}

	/** Whether any ancestor of `id` in NativeKit's pre-update tree is in `set`. */
	function hasOldAncestorIn(id:Int, set:IdSet):Bool {
		var at = oldParent(id);
		while (at != Top && at != Outside) {
			if (set.has(at)) return true;
			at = oldParent(at);
		}
		return false;
	}

	/**
	 * Removes the nodes `gone` and their subtrees. NativeKit removes a subtree with its root and rejects removing a node
	 * already removed, so only the roots, whose parents stay, are sent; a node below one that the update found
	 * elsewhere is sent again with its own subtree, as the removal takes them.
	 */
	function removeAll(gone:Array<Int>):Void {
		if (gone.length == 0) return;
		// An id can be found going twice, by a walk and by the comparison: it is removed once.
		scratchIds.clear();
		var unique = uniqueScratch;
		unique.truncate(0);
		for (id in gone) {
			if (records.exists(id) && !scratchIds.has(id)) {
				scratchIds.add(id);
				unique.push(id);
			}
		}
		// Detach roots from their parents first; if that empties a synthesized scroll/clip parent, cascade it into
		// `unique` before emitting `removed` so NativeKit receives only the top-most removed root.
		var index = 0;
		while (index < unique.length) {
			var id = unique[index++];
			var record = records.get(id);
			if (record == null || scratchIds.has(record.parentId)) continue;
			if (removeChildFromParent(record.parentId, id, record.childIndex) && record.parentId != Top) {
				var parentNode = nodesById.get(record.parentId);
				if (parentNode != null && parentNode.semantics == null && records.exists(record.parentId)
					&& !scratchIds.has(record.parentId)) {
					scratchIds.add(record.parentId);
					unique.push(record.parentId);
				}
			}
		}
		// If a node created and dropped in the same update adopted pre-existing descendants, promote them into
		// `unique` so they are emitted in `removed` rather than forgotten locally while left orphaned in NativeKit.
		var promoteIndex = 0;
		while (promoteIndex < unique.length) {
			var id = unique[promoteIndex++];
			if (!createdIds.has(id)) continue;
			var children = childrenOf.get(id);
			if (children == null) continue;
			for (child in children) {
				if (records.exists(child) && !scratchIds.has(child)) {
					scratchIds.add(child);
					unique.push(child);
				}
			}
		}
		// Emit only top-most pre-existing roots (relative to NativeKit's pre-update tree) so recursive removal never
		// removes an unknown or already-removed descendant.
		removedRootIds.clear();
		for (id in unique) {
			if (createdIds.has(id) || !records.exists(id)) continue;
			if (hasOldAncestorIn(id, scratchIds)) continue;
			removed.push(id);
			removedRootIds.add(id);
		}
		// NativeKit removes every subtree in `removed` before applying node updates, wiping any surviving node that
		// moved out from under a removed ancestor. Re-send every such node with its current subtree.
		if (removedRootIds.count() > 0 && reparentedIds.length > 0) {
			for (id in reparentedIds) {
				if (!scratchIds.has(id) && records.exists(id) && hasOldAncestorIn(id, removedRootIds))
					resendSubtree(id);
			}
		}
		for (id in unique) {
			if (records.exists(id)) forget(id);
		}
	}

	function forget(id:Int):Void {
		records.remove(id);
		surfaceLocalIds.remove(id);
		liveIds.remove(id);
		changedIds.remove(id);
		var children = childrenOf.get(id);
		childrenOf.remove(id);
		if (children == null) return;
		for (child in children) {
			var record = records.get(child);
			if (record == null) continue;
			if (seenAt.get(child) == stamp && record.parentId != id) resendSubtree(child);
			else forget(child);
		}
	}

	/** Sends `id` and every node below it again, as a removal took them from NativeKit. */
	function resendSubtree(id:Int):Void {
		var record = records.get(id);
		if (record == null) return;
		changedIds.add(id);
		var children = childrenOf.get(id);
		if (children != null) {
			for (child in children) resendSubtree(child);
		}
	}

	function appendSubtree(id:Int, output:Array<AccessibilitySnapshotNode>):Void {
		var children = childrenOf.get(id);
		if (children == null) return;
		for (child in children) {
			var record = records.get(child);
			if (record == null) continue;
			output.push(record);
			appendSubtree(child, output);
		}
	}

	function depthOf(id:Int):Int {
		var known = depths.get(id);
		if (known >= 0) return known;
		var record = records.get(id);
		var depth = record == null || record.parentId == Top ? 0 : depthOf(record.parentId) + 1;
		depths.set(id, depth);
		return depth;
	}

	/**
	 * Gives order keys (`child_index`, which NativeKit only compares, `OrderKeys`) to the siblings `siblings` holds from
	 * `start`, the positions in `output` of one parent's projected children, between `low` and `high`; false when a
	 * bounded range has no room, for the caller to order all of them.
	 */
	function orderSiblings(output:Array<AccessibilitySnapshotNode>, siblings:Array<Int>, start:Int,
			low:Int = UnorderedKey, high:Int = KeyLimit):Bool {
		var last = low, ordered = true;
		for (index in start...siblings.length) {
			var key = output[siblings[index]].childIndex;
			if (key <= last || key >= high) {
				ordered = false;
				break;
			}
			last = key;
		}
		if (ordered) return true;
		var keys = orderKeys;
		keys.truncate(0);
		for (index in start...siblings.length) keys.push(output[siblings[index]].childIndex);
		if (!OrderKeys.order(keys, low, high)) return false;
		for (index in 0...keys.length) {
			var position = siblings[start + index];
			var record = output[position];
			var nextKey = keys[index];
			if (record.childIndex != nextKey) {
				// Fresh uncommitted records belong solely to `scratch`; set their key in place without cloning.
				if (records.get(record.id) != record) record.childIndex = nextKey;
				else output[position] = record.withChildIndex(nextKey);
			}
		}
		return true;
	}

}

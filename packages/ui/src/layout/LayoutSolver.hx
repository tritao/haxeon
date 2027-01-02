package haxeon.ui.layout;

import nativekit.ffi.NativeKitUI;
import haxeon.ui.LayoutTransaction.LayoutSceneNode;
import runtime.memory.RawPtr;
import haxeon.platform.app.PlatformClock;
import haxeon.ui.IntIndex;
import haxeon.ui.IntNodeMap;
import haxeon.ui.LayoutAnchor;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutContent;
import haxeon.ui.core.RenderNode;
import haxeon.ui.LayoutPlacer;
import haxeon.ui.LayoutScroll;
import haxeon.ui.LayoutSession;
import haxeon.ui.OrderKeys;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.TextRuns;
import haxeon.ui.TextStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutStyle.LayoutAlignmentX;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle.LayoutDistribution;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.LayoutStyle.LayoutSelfAlignment;
import haxeon.ui.LayoutStyle.LayoutWrapMode;

/**
 * Lays a `RenderNode` tree out (ADR 0009). Each axis is solved in two passes: fit sizes go up, a box fitting its flow
 * children with padding and gaps, and sizes come down, percent children taking their share of the parent's inner size,
 * then growing children sharing what is left by weight, or, when it is short, the largest children shrinking first down
 * to their minimums. Widths are solved first, so text wraps at its width before heights are. Positions follow, from the
 * distribution along the flow and the alignment across it, and last absolute nodes are placed against their parent or
 * their anchor.
 *
 * A text node holds its text as if it were its one flow child: a top-to-bottom node gives it the whole inner width, a
 * left-to-right one its unwrapped width at most. A node that clips an axis scrolls it, so its children keep their sizes
 * there and its content does not set its minimum.
 */
internal class LayoutSolver {
	/**
	 * Whether this solver keeps each node's box on the node (ADR 0011, section 6), as a session's solver does: a box
	 * follows a mounted node through replacements of the same ID. Detached storage can be reused. A solver that does not
	 * (a verification reference, laying out the same nodes) keeps its boxes by node ID instead.
	 */
	final ownsNodes:Bool;
	final measure:TextMeasure = TextMeasure();
	final spread:Spread = Spread();
	var session:Null<LayoutSession> = null;
	var fallbackMeasure:Null<LayoutMeasureCallback> = null;
	var viewportWidth:Float = 0.0;
	var viewportHeight:Float = 0.0;

	/** Seconds the last solve took, without the text it measured. */
	public private(set) var solveSeconds:Float = 0.0;

	/** Seconds the last solve spent measuring text. */
	public private(set) var textSeconds:Float = 0.0;

	/** Nodes in the tree the last solve laid out, and those of them it laid out again; the rest kept their layout. */
	public private(set) var nodes:Int = 0;
	public private(set) var nodesLaidOut:Int = 0;

	/** Content measurements the last solve asked for, answered from earlier ones, and made. */
	public private(set) var measureRequests:Int = 0;
	public private(set) var measureHits:Int = 0;
	public private(set) var measureCalls:Int = 0;

	public function new(ownsNodes:Bool = true) {
		this.ownsNodes = ownsNodes;
		locator = LayoutLocator(this);
	}

	/** `LayoutLocator.locate`: where node `id` is in the scroll content being settled, put in `out`. */
	internal function locateInContent(id:Int, out:LayoutLocator):Bool {
		var content = locatingIn;
		var box = ownsNodes ? laidOutBox(id) : referenceBox(id);
		if (content == null || box == null || box == content) return false;
		var x = 0.0, y = 0.0;
		var at:Null<LayoutBox> = box;
		while (at != null && at != content) {
			x += at.relX;
			y += at.relY;
			at = at.parentBox;
		}
		if (at == null) return false;
		out.set(x, y, single(box.width), single(box.height));
		return true;
	}

	/** Text is measured with `session`'s fonts; Custom nodes without content of their own with `fallback`. */
	public function attach(session:LayoutSession, fallback:Null<LayoutMeasureCallback>):Void {
		if (this.session != session) clearUnwrappedCache();
		this.session = session;
		this.fallbackMeasure = fallback;
	}

	/**
	 * Lays `root` out in a `width` by `height` viewport of `pixelScale` device pixels per layout unit. With `retain`, it
	 * lays out again only what the nodes' marks reach (ADR 0009, decision 3; ADR 0011, section 6): a subtree none of whose
	 * nodes changed keeps its sizes when it is given the size it had, and its arrangement when given both. Without it, or
	 * when the viewport or fonts changed, it lays everything out; when the pixel scale changed, it places everything.
	 */
	internal function solve(root:RenderNode, width:Float, height:Float, retain:Bool = false,
			pixelScale:Float = 1.0):Void {
		if (!pixelScale.isFinite() || pixelScale <= 0.0) throw Exception("Layout pixel scale must be positive");
		var timing = session != null && session.measureCost;
		textSeconds = 0.0;
		measureRequests = 0;
		measureHits = 0;
		measureCalls = 0;
		var started = timing ? PlatformClock.now() : 0.0;
		everything = !retain || everythingNext || width != viewportWidth || height != viewportHeight;
		everythingNext = false;
		viewportWidth = width;
		viewportHeight = height;
		solveStamp++;
		nodesLaidOut = 0;
		if (!everything && ownsNodes) markChanges();
		leaving.truncate(0);
		remeasured.truncate(0);
		addedBoxes.truncate(0);
		addedIndices.truncate(0);
		var previousRoot = rootBox;
		var top = visit(root, null);
		top.attachStamp = solveStamp;
		rootBox = top;
		if (previousRoot != null && previousRoot != top) leaving.push(previousRoot);
		for (box in leaving) detach(box);
		compactStacking();
		keepRechecked();
		var kept = 0;
		for (box in special) {
			var node = box.node;
			if (box.attached && (node.scroll != null || node.anchor != null || node.placer != null))
				special[kept++] = box;
			else box.special = false;
		}
		special.truncate(kept);
		nodes = top.size;
		if (!ownsNodes) prune();
		// Content is measured unconstrained where sizes are fitted again: in subtrees with a change.
		for (box in remeasured) measureContent(box, -1.0);
		layOut(top, -1.0, -1.0, true);
		top.relX = 0.0;
		top.relY = 0.0;
		// World geometry composed before this placement is out of date; what placing reads is composed again.
		worldEpoch++;
		placementChanges = 0;
		var all = everything || !ownsNodes || pixelScale != this.pixelScale;
		this.pixelScale = pixelScale;
		if (!all) {
			for (box in special) stampPath(box);
		}
		// Placed subtrees go after everything else, so their placers read scroll offsets settled anywhere in the tree.
		placedLater.truncate(0);
		placeTree(top, all);
		for (first in placedLater) placeSubtree(first);
		worldEpoch++;
		solveSeconds = timing ? PlatformClock.now() - started - textSeconds : 0.0;
	}

	/** Lays everything out on the next solve: what measures text changed, as fonts do. */
	public function invalidate():Void {
		everythingNext = true;
		clearUnwrappedCache();
	}

	static inline final MAX_UNWRAPPED_CACHE = 1024;
	final unwrappedCache:Map<String, UnwrappedMeasure> = Map();
	var unwrappedCacheCount:Int = 0;

	function clearUnwrappedCache():Void {
		if (unwrappedCacheCount > 0) {
			unwrappedCache.clear();
			unwrappedCacheCount = 0;
		}
	}

	/** How the last solve differs from `reference`'s, a full solve of the same tree; null when it does not. */
	internal function differenceFrom(reference:LayoutSolver):Null<String> {
		if (nodes != reference.nodes) return "it laid out " + nodes + " nodes, a full solve " + reference.nodes;
		var mine:Array<LayoutBox> = [], theirs:Array<LayoutBox> = [];
		var root = rootBox, referenceRoot = reference.rootBox;
		if (root != null) eachInTreeOrder(root, box -> mine.push(box));
		if (referenceRoot != null) reference.eachInTreeOrder(referenceRoot, box -> theirs.push(box));
		if (mine.length != theirs.length)
			return "it holds " + mine.length + " boxes, a full solve " + theirs.length;
		for (index in 0...mine.length) {
			var a = mine[index], b = theirs[index];
			var aShown = a.text?.shown, bShown = b.text?.shown;
			var field = a.node.nodeId != b.node.nodeId ? "node" : a.x != b.x ? "x" : a.y != b.y ? "y" : a.width
				!= b.width
				? "width" : a.height
				!= b.height ? "height" : a.textX != b.textX ? "text x" : a.textY != b.textY ? "text y" : a.textWidth
				!= b.textWidth ? "text width" : (a.hasBaseline != b.hasBaseline
				|| (a.hasBaseline && a.baseline != b.baseline)) ? "baseline" : (a.scrollX != b.scrollX
				|| a.scrollY != b.scrollY) ? "scroll" : a.hidden != b.hidden ? "hidden" : aShown
				!= bShown ? "shown text" : null;
			if (field != null) {
				return "node " + a.node.nodeId + " (" + index + ") differs in " + field + ": " + a.x + "," + a.y + " "
					+ a.width
					+ "x" + a.height + ", a full solve " + b.x + "," + b.y + " " + b.width + "x" + b.height;
			}
		}
		return null;
	}

	/** Boxes kept between solves by node ID, when the solver does not own its nodes, and the solve that collects them now. */
	final retainedById:IntIndex = IntIndex();
	final retainedBoxes:Array<LayoutBox> = [];
	var solveStamp:Int = 0;
	/** Whether this solve lays everything out, and the next one must. */
	var everything:Bool = true;
	var everythingNext:Bool = false;
	/** The boxes a layout pass sizes, in tree order: their widths, and then their heights. */
	final fitted:Array<LayoutBox> = [];
	final widthsAssigned:Array<LayoutBox> = [];
	final heightsAssigned:Array<LayoutBox> = [];
	/** The root box of the last solve, and the boxes it laid out by their node's ID, when this solver owns its nodes. */
	var rootBox:Null<LayoutBox> = null;
	final byId:IntNodeMap<LayoutBox> = IntNodeMap(256);
	/** This solve's boxes that left the tree, and those whose content is measured again. */
	final leaving:Array<LayoutBox> = [];
	final remeasured:Array<LayoutBox> = [];
	// Local to this solver. Visiting finishes before detachment, so a box freed in a solve
	// can only be rebound in a later solve, after every old child list has been read.
	static inline final MAX_SPARE_BOXES = 512;
	static inline final MAX_SPARE_TEXT_SIZES = 256;
	final spareBoxes:Array<LayoutBox> = [];
	final spareTextSizes:Array<TextSize> = [];

	/** Forgets the boxes of nodes the last solve did not collect, and what was measured of them. */
	function prune():Void {
		var kept = 0;
		retainedById.clear();
		for (box in retainedBoxes) {
			if (box.seen == solveStamp) {
				retainedById.set(box.node.nodeId, kept);
				retainedBoxes[kept++] = box;
			}
		}
		retainedBoxes.truncate(kept);
	}

	/** Brings the hit-test bounds and paint order up to date with the last solve. */
	public function resolve():Void {
		resolveHitTesting();
	}

	/** How many boxes the last solve placed differently from before. */
	public private(set) var placementChanges:Int = 0;

	/** Device pixels per layout unit: the grid placement puts every box's edges on (`settleOutputs`). */
	var pixelScale:Float = 1.0;

	/** Moved by each solve's placement: world geometry composed at another epoch is composed again when read. */
	var worldEpoch:Int = 0;

	/**
	 * Composes `box`'s world geometry, once per epoch, from its ancestors' (ADR 0011, section 4): its world
	 * transform; whether it is drawn; the clip it inherits in viewport coordinates (the viewport at the root, the
	 * parent's clip for its children, and for a floating node the parent's own clip and bounds when it is clipped to its
	 * parent, else nothing but the viewport); and the clip its children inherit.
	 */
	function ensureWorld(box:LayoutBox):Void {
		if (box.worldEpoch == worldEpoch) return;
		var parent = box.parentBox;
		if (parent != null) ensureWorld(parent);
		box.composeWorld(parent);
		box.worldEpoch = worldEpoch;
		var style = box.node.storedStyle;
		ensureVisible(box);
		if (parent == null) box.setClip(0.0, 0.0, viewportWidth, viewportHeight);
		else if (style.positioning == LayoutPositioning.Absolute) {
			if (style.clipToParent) {
				worldBounds(parent, current);
				box.setClip(parent.clipX, parent.clipY, parent.clipWidth, parent.clipHeight);
				box.intersectClip(current);
			} else {
				box.setClip(0.0, 0.0, viewportWidth, viewportHeight);
			}
		} else {
			box.setClip(parent.childClipX, parent.childClipY, parent.childClipWidth, parent.childClipHeight);
		}
		box.childClipX = box.clipX;
		box.childClipY = box.clipY;
		box.childClipWidth = box.clipWidth;
		box.childClipHeight = box.clipHeight;
		if (style.clipHorizontal || style.clipVertical) {
			worldBounds(box, current);
			box.intersectChildClip(current, style.clipHorizontal, style.clipVertical);
		}
	}

	/** Whether `box` is drawn, once per epoch: it, and each of its ancestors, visible and not hidden. */
	function ensureVisible(box:LayoutBox):Void {
		if (box.visibleEpoch == worldEpoch) return;
		var parent = box.parentBox;
		if (parent != null) ensureVisible(parent);
		box.visible = (parent == null || parent.visible) && box.node.storedStyle.visible && !box.hidden;
		box.visibleEpoch = worldEpoch;
	}

	/** Whether `box` is drawn, as last laid out: what reading its whole geometry would say, without making it. */
	internal function drawnOfBox(box:LayoutBox):Bool {
		if (!box.attached) {
			var item = box.item;
			return item != null && item.visible;
		}
		ensureVisible(box);
		return box.visible;
	}

	/**
	 * `box`'s bounds in viewport coordinates intersected with the clip it inherits, as its resolved item's
	 * `clippedViewportBounds` would be, without making the item.
	 */
	internal function clippedBoundsOfBox(box:LayoutBox):Rect {
		if (!box.attached) {
			var item = box.item;
			return item == null ? Rect(0.0, 0.0, 0.0, 0.0) : item.clippedViewportBounds();
		}
		worldBounds(box, current);
		var left = current.x.max(box.clipX), top = current.y.max(box.clipY);
		var right = (current.x + current.width).min(box.clipX + box.clipWidth);
		var bottom = (current.y + current.height).min(box.clipY + box.clipHeight);
		return Rect(left, top, (right - left).max(0.0), (bottom - top).max(0.0));
	}

	/** `box`'s bounds in viewport coordinates, unclipped, as its resolved item's `viewportBounds` would be. */
	internal function boundsOfBox(box:LayoutBox):Rect {
		if (!box.attached) {
			var item = box.item;
			return item == null ? Rect(0.0, 0.0, 0.0, 0.0) : item.viewportBounds();
		}
		worldBounds(box, current);
		return Rect(current.x, current.y, current.width, current.height);
	}

	/**
	 * The resolved geometry of `box`, made when asked (ADR 0011, section 4): its layout bounds, world transform, the clip
	 * it inherits in viewport coordinates, the bounds of its children relative to its padded origin, whether it is
	 * drawn, and its baseline. One equal to the item it last had is that same item. A box the last solve did not lay out
	 * keeps the item it had.
	 */
	internal function itemOfBox(box:LayoutBox):Null<ResolvedLayoutItem> {
		if (!box.attached) return box.item;
		return itemAt(box);
	}

	function itemAt(box:LayoutBox):ResolvedLayoutItem {
		ensureWorld(box);
		var previous = box.item;
		if (previous != null && box.itemEpoch == worldEpoch) return previous;
		var style = box.node.storedStyle;
		var left = 0.0, top = 0.0, right = 0.0, bottom = 0.0, any = false;
		var originX = box.x + style.padding.left, originY = box.y + style.padding.top;
		for (childBox in box.children) {
			var childLeft = childBox.x - originX, childTop = childBox.y - originY;
			if (!any) {
				left = childLeft;
				top = childTop;
				right = childLeft + childBox.outWidth;
				bottom = childTop + childBox.outHeight;
				any = true;
			} else {
				left = left.min(childLeft);
				top = top.min(childTop);
				right = right.max(childLeft + childBox.outWidth);
				bottom = bottom.max(childTop + childBox.outHeight);
			}
		}
		var flags = (box.visible ? 1 : 0) | (box.ownBaseline ? 2 : 0);
		var baseline = box.ownBaseline ? single(box.y + box.outBaseline) : 0.0;
		var text = box.text;
		var shown = text?.shown;
		var item = (previous != null && previous.shownText == shown && previous.flags == flags && previous.x == box.x
			&& previous.y == box.y
			&& previous.width == box.outWidth && previous.height == box.outHeight && previous.baseline == baseline
			&& previous.clipBounds.x == box.clipX && previous.clipBounds.y == box.clipY
			&& previous.clipBounds.width == box.clipWidth && previous.clipBounds.height == box.clipHeight
			&& previous.contentBounds.x == left && previous.contentBounds.y == top
			&& previous.contentBounds.width == right - left && previous.contentBounds.height == bottom - top
			&& previous.transform.a == box.wa && previous.transform.b == box.wb && previous.transform.c == box.wc
			&& previous.transform.d == box.wd && previous.transform.tx == box.wtx
			&& previous.transform.ty == box.wty) ? previous : ResolvedLayoutItem(box.node.nodeId, flags, box.x,
			box.y,
			box.outWidth, box.outHeight, Rect(box.clipX, box.clipY, box.clipWidth, box.clipHeight),
			Rect(left, top, right - left, bottom - top), Transform2D(box.wa, box.wb, box.wc, box.wd, box.wtx,
			box.wty), baseline, shown);
		box.item = item;
		box.itemEpoch = worldEpoch;
		return item;
	}

	/** The resolved geometry of the node the last solve laid out with `id`, or null when it is not in that tree. */
	internal function itemOfId(id:Int):Null<ResolvedLayoutItem> {
		var box = laidOutBox(id);
		return box == null ? null : itemAt(box);
	}

	/** Every node's resolved geometry, in tree order: for tests and tools; a frame asks per node. */
	internal function items():Array<ResolvedLayoutItem> {
		var out:Array<ResolvedLayoutItem> = [];
		var root = rootBox;
		if (root != null) eachInTreeOrder(root, box -> out.push(itemAt(box)));
		return out;
	}

	/** Calls `visit` for `box` and every box below it, in tree order. */
	function eachInTreeOrder(box:LayoutBox, visit:(LayoutBox) -> Void):Void {
		visit(box);
		for (child in box.children) eachInTreeOrder(child, visit);
	}

	/**
	 * The IDs of the nodes from the root down to the topmost one under (`x`, `y`) in viewport coordinates that takes the
	 * pointer, into `path`; empty when none does. Topmost is last in paint order: by stacking context (floating nodes by
	 * z-index, overlays above them, each inside its owner's), then in tree order.
	 */
	public function hitTest(x:Float, y:Float, path:Array<Int>):Void {
		path.truncate(0);
		hitBest = null;
		var root = rootBox;
		if (root != null) visitHit(root, x, y);
		var at = hitBest;
		while (at != null) {
			path.push(at.id);
			at = at.parentBox;
		}
		path.reverse();
	}

	var hitBest:Null<LayoutBox> = null;

	function visitHit(box:LayoutBox, x:Float, y:Float):Void {
		ensureWorld(box);
		if (!box.visible) return;
		// The pruning bounds are in the box's own space, before its world transform: the point is taken there.
		var determinant = box.wa * box.wd - box.wb * box.wc;
		if (determinant.abs() < 0.000001) return;
		var dx = x - box.wtx, dy = y - box.wty;
		var localX = (box.wd * dx - box.wc * dy) / determinant, localY = (box.wa * dy - box.wb * dx) / determinant;
		if (!inside(box.hitX, box.hitY, box.hitWidth, box.hitHeight, localX, localY)) return;
		if (box.hitChildren) {
			for (child in box.children) visitHit(child, x, y);
		}
		var best = hitBest;
		if (box.hitSelf && hitsSelf(box, x, y, localX, localY) && (best == null || paintsAbove(box, best)))
			hitBest = box;
	}

	/** Whether box `a` paints above box `b`: by its stacking context's rank, then its key within the context. */
	static inline function paintsAbove(first:LayoutBox, second:LayoutBox):Bool {
		return first.layerRank != second.layerRank ? first.layerRank > second.layerRank : first.paintKey
			> second.paintKey;
	}

	function hitsSelf(box:LayoutBox, x:Float, y:Float, localX:Float, localY:Float):Bool {
		if (!inside(box.clipX, box.clipY, box.clipWidth, box.clipHeight, x, y)) return false;
		if (!inside(0.0, 0.0, box.outWidth, box.outHeight, localX - box.x, localY - box.y)) return false;
		var rects = box.rangeRects;
		if (rects == null || !box.node.hasTextRange()) return true;
		// Over its parent's text, it takes the pointer only over the range's own rectangles, not all of their union.
		var textX = localX - box.x + box.rangeLeft, textY = localY - box.y + box.rangeTop;
		var index = 0;
		while (index < rects.length) {
			if (inside(rects[index], rects[index + 1], rects[index + 2], rects[index + 3], textX, textY)) return true;
			index += 4;
		}
		return false;
	}

	static inline function inside(rx:Float, ry:Float, rw:Float, rh:Float, x:Float, y:Float):Bool {
		return rw > 0.0 && rh > 0.0 && x >= rx && x <= rx + rw && y >= ry && y <= ry + rh;
	}

	/**
	 * Each node's hit-test pruning bounds and paint-order key. The bounds are in the node's own space, before its world
	 * transform, so a scroll above it leaves them as they are: they are recomputed only where a mark shows a placement,
	 * an input or the children changed (ADR 0011, section 4). The stacking order is rebuilt only when the solve changed
	 * something.
	 */
	function resolveHitTesting():Void {
		var root = rootBox;
		if (root == null) return;
		var all = everything || !ownsNodes;
		if (!all && !stackingChanged && !stackAdded()) stackingChanged = true;
		if (all || stackingChanged) rebuildStacking();
		stackingChanged = false;
		addedBoxes.truncate(0);
		addedIndices.truncate(0);
		refreshHitBounds(root, all);
	}

	/**
	 * How the hit-test bounds and paint order the last resolve kept differ from ones rebuilt whole; null when they do
	 * not. Leaves the rebuilt ones.
	 */
	internal function hitTestingDifference():Null<String> {
		var root = rootBox;
		if (root == null) return null;
		var kept:Array<Float> = [];
		var order:Array<LayoutBox> = [];
		var owners:Array<Null<LayoutBox>> = [];
		var members:Array<Array<LayoutBox>> = [];
		eachInTreeOrder(root, box -> {
			order.push(box);
			kept.push(box.hitX);
			kept.push(box.hitY);
			kept.push(box.hitWidth);
			kept.push(box.hitHeight);
			kept.push(box.layerRank);
			kept.push(box.paintKey);
			owners.push(box.owner);
			if (box.owner == box) members.push(box.ownStacking().members.copy());
		});
		rebuildStacking();
		refreshHitBounds(root, true);
		var context = 0;
		for (index in 0...order.length) {
			var box = order[index], at = index * 6;
			// A rebuild keeps every key whose order is right, so a kept key it changes was out of order.
			if (kept[at] != box.hitX || kept[at + 1] != box.hitY || kept[at + 2] != box.hitWidth
				|| kept[at + 3] != box.hitHeight || kept[at + 4] != box.layerRank || kept[at + 5] != box.paintKey
				|| owners[index] != box.owner) {
				return "node " + box.node.nodeId + " (" + index + ") kept hit bounds " + kept[at] + "," + kept[at + 1]
					+ " "
					+ kept[at + 2] + "x" + kept[at + 3] + " rank " + kept[at + 4] + " key " + kept[at + 5]
					+ ", rebuilt "
					+ box.hitX + "," + box.hitY + " " + box.hitWidth + "x" + box.hitHeight + " rank " + box.layerRank
					+ " key " + box.paintKey + (owners[index] != box.owner ? " (another context)" : "");
			}
			if (box.owner != box) continue;
			var before = members[context++], after = box.ownStacking().members;
			for (member in 0...before.length.min(after.length)) {
				if (before[member] != after[member]) {
					return "context " + box.node.nodeId + " member " + member + " kept node "
						+ before[member].node.nodeId
						+ ", rebuilt " + after[member].node.nodeId;
				}
			}
			if (before.length != after.length) {
				return "context " + box.node.nodeId + " kept " + before.length
					+ " members, rebuilt " + after.length;
			}
		}
		return null;
	}

	/**
	 * What hit testing reads of each node, as laid out, and the stacking contexts and their paint order; and each box's
	 * place in tree order, which paint order falls back on.
	 */
	function rebuildStacking():Void {
		var root = rootBox;
		if (root == null) return;
		stackBox(root, null);
		nextRank = 0;
		rankContext(root);
		eachInTreeOrder(root, box -> {
			var owner = box.owner;
			var rank = owner == null ? 0 : owner.ownRank;
			if (rank != box.layerRank && ownsNodes) box.node.markOrder();
			box.layerRank = rank;
			box.stacked = owner != null;
			owner?.ownStacking()?.members?.push(box);
		});
		// Paint order within each context (ADR 0010, section 7): its members keep the keys they had where the order allows,
		// so a member coming or going is published alone.
		eachInTreeOrder(root, box -> {
			if (box.owner != box) return;
			var members = box.ownStacking().members;
			paintKeys.truncate(0);
			for (member in members) paintKeys.push(member.paintKey);
			if (OrderKeys.ordered(paintKeys)) return;
			OrderKeys.order(paintKeys);
			for (index in 0...members.length) {
				var member = members[index];
				if (member.paintKey == paintKeys[index]) continue;
				member.paintKey = paintKeys[index];
				if (ownsNodes) member.node.markOrder();
			}
		});
	}

	final paintKeys:Array<Int> = [];

	function stackBox(box:LayoutBox, parent:Null<LayoutBox>):Void {
		var node = box.node;
		box.id = node.nodeId;
		box.hitSelf = node.hitSelf;
		box.hitChildren = node.hitChildren;
		var style = node.storedStyle;
		box.zIndex = style.zIndex;
		box.absolute = style.positioning == LayoutPositioning.Absolute;
		box.overlay = style.overlay;
		box.startStacking(parent == null || box.absolute);
		if (parent == null) {
			box.owner = box.overlayOwner = box;
		} else if (box.absolute) {
			var owner = style.overlay ? parent.overlayOwner : parent.owner;
			if (owner != null) {
				var stacking = owner.ownStacking();
				if (style.overlay) stacking.overlayChildren.push(box);
				else stacking.floatingChildren.push(box);
			}
			box.owner = box;
			box.overlayOwner = style.overlay ? box : parent.overlayOwner;
		} else {
			box.owner = parent.owner;
			box.overlayOwner = parent.overlayOwner;
		}
		for (child in box.children) stackBox(child, box);
	}

	static inline final HitMarks:Int = RenderNode.InputsChanged | RenderNode.ChildrenChanged | RenderNode.ChangedBelow
		| RenderNode.PlacementChanged | RenderNode.PlacedBelow;

	/**
	 * Recomputes the pruning bounds of the box at `index` where it or something below it changed, or everywhere with
	 * `all`: the area it takes the pointer in, its own rectangle when it takes it itself, joined with its children's,
	 * each brought into its space by the child's own transform. Visibility and inherited clips are left to the hit test,
	 * so the bounds hold whatever scrolls or hides above.
	 */
	function refreshHitBounds(box:LayoutBox, all:Bool):Void {
		if (!all && !isDirty(box) && box.node.marks & HitMarks == 0) return;
		var x0 = 0.0, y0 = 0.0, x1 = 0.0, y1 = 0.0, any = false;
		if (box.hitSelf && box.outWidth > 0.0 && box.outHeight > 0.0) {
			x0 = box.x;
			y0 = box.y;
			x1 = box.x + box.outWidth;
			y1 = box.y + box.outHeight;
			any = true;
		}
		for (childBox in box.children) {
			refreshHitBounds(childBox, all);
			if (box.hitChildren && childBox.hitWidth > 0.0 && childBox.hitHeight > 0.0) {
				// The child's corners through its own transform, which takes its space into this box's.
				var a = childBox.la,
					b = childBox.lb,
					c = childBox.lc,
					d = childBox.ld,
					tx = childBox.ltx,
					ty = childBox.lty;
				var left = childBox.hitX, top = childBox.hitY;
				var right = left + childBox.hitWidth, bottom = top + childBox.hitHeight;
				var ax = a * left + c * top + tx, ay = b * left + d * top + ty;
				var bx = a * right + c * top + tx, by = b * right + d * top + ty;
				var cx = a * left + c * bottom + tx, cy = b * left + d * bottom + ty;
				var ex = a * right + c * bottom + tx, ey = b * right + d * bottom + ty;
				var minX = ax.min(bx).min(cx.min(ex));
				var maxX = ax.max(bx).max(cx.max(ex));
				var minY = ay.min(by).min(cy.min(ey));
				var maxY = ay.max(by).max(cy.max(ey));
				if (!any) {
					x0 = minX;
					y0 = minY;
					x1 = maxX;
					y1 = maxY;
					any = true;
				} else {
					x0 = x0.min(minX);
					y0 = y0.min(minY);
					x1 = x1.max(maxX);
					y1 = y1.max(maxY);
				}
			}
		}
		box.hitX = any ? x0 : 0.0;
		box.hitY = any ? y0 : 0.0;
		box.hitWidth = any ? x1 - x0 : 0.0;
		box.hitHeight = any ? y1 - y0 : 0.0;
	}

	/** Boxes a solve found in a child list unstacked, with their index there, in the order the solve met them. */
	final addedBoxes:Array<LayoutBox> = [];
	final addedIndices:Array<Int> = [];
	final gathered:Array<LayoutBox> = [];

	/**
	 * Stacks the boxes the solve's child lists brought (ADR 0010, section 7): each subtree, in tree order, right after
	 * the member of its stacking context that comes before it in tree order, with keys between its neighbours'. A child
	 * met before its parent was stacked is stacked with its parent's subtree. False when the order cannot be kept so,
	 * for a rebuild: a new stacking context, or a member not where its key says.
	 */
	function stackAdded():Bool {
		var root = rootBox;
		if (root == null || !root.stacked) return addedBoxes.length == 0 && root == null;
		for (index in 0...addedBoxes.length) {
			var box = addedBoxes[index], parent = box.parentBox;
			if (box.stacked || !box.attached || parent == null || !parent.stacked) continue;
			// What comes before it in its context: the last stacked member below the nearest earlier sibling in the
			// context, or its parent.
			var before = parent, siblings = parent.children, at = addedIndices[index] - 1;
			while (at >= 0) {
				var sibling = siblings[at--];
				if (sibling.absolute || !sibling.stacked) continue;
				before = lastStacked(sibling);
				break;
			}
			var context = parent.owner;
			// A context gone since its members were stacked is left to a rebuild.
			var stacking = context?.stacking;
			if (context == null || stacking == null) return false;
			gathered.truncate(0);
			if (!gather(box, parent, context)) return false;
			var members = stacking.members;
			var position = memberIndex(members, before);
			if (position < 0) return false;
			var insertAt = position + 1;
			var count = gathered.length;
			var oldLength = members.length;
			if (insertAt == oldLength) {
				for (offset in 0...count) members.push(gathered[offset]);
			} else {
				for (_ in 0...count) members.push(gathered[0]);
				var tail = oldLength - 1;
				while (tail >= insertAt) {
					members[tail + count] = members[tail];
					tail--;
				}
				for (offset in 0...count) members[insertAt + offset] = gathered[offset];
			}
			orderInserted(members, insertAt, count);
		}
		return true;
	}

	/** Collects `box` and its subtree in tree order into `gathered` as members of `context`; false at a new context. */
	function gather(box:LayoutBox, parent:LayoutBox, context:LayoutBox):Bool {
		if (box.absolute || box.stacked) return false;
		box.startStacking(false);
		box.owner = context;
		box.overlayOwner = parent.overlayOwner;
		if (box.layerRank != context.ownRank && ownsNodes) box.node.markOrder();
		box.layerRank = context.ownRank;
		box.paintKey = OrderKeys.Unordered;
		box.stacked = true;
		gathered.push(box);
		for (child in box.children) {
			if (child.parentBox == box && !gather(child, box, context)) return false;
		}
		return true;
	}

	/** The last stacked member of its context at or below `box`, in tree order. */
	static function lastStacked(box:LayoutBox):LayoutBox {
		var at = box;
		while (true) {
			var children = at.children, index = children.length - 1, next:Null<LayoutBox> = null;
			while (index >= 0) {
				var child = children[index--];
				if (child.parentBox == at && !child.absolute && child.stacked) {
					next = child;
					break;
				}
			}
			if (next == null) return at;
			at = next;
		}
	}

	/** Where `box` is in `members`, found by its key; -1 when it is not there. */
	static function memberIndex(members:Array<LayoutBox>, box:LayoutBox):Int {
		var key = box.paintKey, bottom = 0, top = members.length;
		while (bottom < top) {
			var middle = (bottom + top) >> 1;
			if (members[middle].paintKey < key) bottom = middle + 1;
			else top = middle;
		}
		return bottom < members.length && members[bottom] == box ? bottom : -1;
	}

	/**
	 * Gives the `count` members from `at` keys between their neighbours': within a window around them, doubled until
	 * it has room, so only the members that came and a few neighbours change keys, each marked to be published again.
	 */
	function orderInserted(members:Array<LayoutBox>, at:Int, count:Int):Void {
		var radius = 4;
		while (true) {
			var from = (at - radius).max(0), to = members.length.min(at + count + radius);
			var low = from == 0 ? OrderKeys.Unordered : members[from - 1].paintKey;
			var high = to == members.length ? OrderKeys.Limit : members[to].paintKey;
			paintKeys.truncate(0);
			for (index in from...to) paintKeys.push(members[index].paintKey);
			if (OrderKeys.order(paintKeys, low, high)) {
				for (index in from...to) {
					var member = members[index], key = paintKeys[index - from];
					if (member.paintKey == key) continue;
					member.paintKey = key;
					if (ownsNodes) member.node.markOrder();
				}
				return;
			}
			radius *= 2;
		}
	}

	/** Takes `box` out of its context's members; a box that owns a context changes the contexts, for a rebuild. */
	function unstack(box:LayoutBox):Void {
		if (!box.stacked) return;
		// Unstacked even when the order is to be rebuilt: a rebuild reaches only the boxes in the tree, and this one may
		// come back.
		box.stacked = false;
		if (stackingChanged) return;
		var context = box.owner;
		var stacking = context == null || context == box ? null : context.stacking;
		if (stacking == null) {
			stackingChanged = true;
			return;
		}
		if (stacking.removals++ == 0) changedContexts.push(stacking);
	}

	final changedContexts:Array<StackingContext> = [];

	/** Remove all departing members in one pass per context before another solve can reuse their boxes. */
	function compactStacking():Void {
		for (context in changedContexts) {
			var members = context.members;
			var kept = 0;
			for (member in members) {
				if (member.stacked) {
					if (members[kept] != member) members[kept] = member;
					kept++;
				}
			}
			if (members.length - kept != context.removals) stackingChanged = true;
			members.truncate(kept);
			context.removals = 0;
		}
		changedContexts.truncate(0);
	}

	/**
	 * Unstacks `box` and its subtree. A box's child list is rebuilt only when it is visited, so a child that moved under
	 * another parent since may still be listed: it is the other parent's, as its parent says.
	 */
	function unstackSubtree(box:LayoutBox):Void {
		unstack(box);
		for (child in box.children) {
			if (child.parentBox == box) unstackSubtree(child);
		}
	}

	var nextRank:Int = 0;
	/** Whether a solve since the last rebuild changed what the stacking order reads, found by `collect`. */
	var stackingChanged:Bool = true;

	/**
	 * Ranks the stacking context `owner` and those nested in it in paint order: floating children below zero z-index,
	 * the context itself, floating children at or above zero, then overlays; equal z-indexes keep tree order.
	 */
	function rankContext(box:LayoutBox):Void {
		var stacking = box.ownStacking();
		sortByZ(stacking.floatingChildren);
		for (child in stacking.floatingChildren) {
			if (child.zIndex < 0) rankContext(child);
		}
		box.ownRank = nextRank++;
		for (child in stacking.floatingChildren) {
			if (child.zIndex >= 0) rankContext(child);
		}
		sortByZ(stacking.overlayChildren);
		for (child in stacking.overlayChildren) rankContext(child);
	}

	/** A stable sort by z-index; the lists are short. */
	function sortByZ(list:Array<LayoutBox>):Void {
		for (i in 1...list.length) {
			var value = list[i], z = value.zIndex, j = i - 1;
			while (j >= 0 && list[j].zIndex > z) {
				list[j + 1] = list[j];
				j--;
			}
			list[j + 1] = value;
		}
	}

	/** The box the last solve laid out for the node with `id`, or null when it is not in that tree. */
	function laidOutBox(id:Int):Null<LayoutBox> {
		var box = byId.get(id);
		return box != null && box.attached && box.node.nodeId == id ? box : null;
	}

	/** The text the node with ID `id` shows instead of its own, as last laid out; null when it shows all of it. */
	public function shownText(id:Int):Null<String> {
		var box = laidOutBox(id);
		var text = box?.text;
		return text?.shown;
	}

	/** The runs of the cut text the node with ID `id` shows (`shownText`), or null when it shows all of its text. */
	public function shownRuns(id:Int):Null<TextRuns> {
		var box = laidOutBox(id);
		var text = box?.text;
		return text == null || text.shown == null ? null : text.shownRuns;
	}

	/**
	 * Writes the geometry of the node with ID `id` into its scene record at `record`, as the last solve placed it, with
	 * where it paints (ADR 0010, section 7): its paint rank and key, its anchor and its transform relative to it, the clip
	 * it inherits. Returns the node flags it decides, hidden and drawn. A node the last solve did not see gets zero
	 * geometry and paints nowhere.
	 */
	public unsafe function writePlacement(id:Int, record:RawPtr<LayoutSceneNode>):Int {
		var box = laidOutBox(id);
		if (box == null) {
			record.ref.x = 0.0;
			record.ref.y = 0.0;
			record.ref.width = 0.0;
			record.ref.height = 0.0;
			record.ref.textX = 0.0;
			record.ref.textY = 0.0;
			record.ref.textWidth = 0.0;
			record.ref.baseline = cast Float.NaN;
			record.ref.scrollX = 0.0;
			record.ref.scrollY = 0.0;
			record.ref.paintRank = 0;
			record.ref.paintKey = 0;
			record.ref.anchor = 0;
			record.ref.clipSource = 0;
			record.ref.placed.a = 1.0;
			record.ref.placed.b = 0.0;
			record.ref.placed.c = 0.0;
			record.ref.placed.d = 1.0;
			record.ref.placed.tx = 0.0;
			record.ref.placed.ty = 0.0;
			return 0;
		}
		record.ref.x = cast box.x;
		record.ref.y = cast box.y;
		record.ref.width = cast box.outWidth;
		record.ref.height = cast box.outHeight;
		record.ref.textX = cast box.outTextX;
		record.ref.textY = cast box.outTextY;
		record.ref.textWidth = cast box.textWidth;
		record.ref.baseline = cast(box.ownBaseline ? box.y + box.outBaseline : Float.NaN);
		record.ref.scrollX = cast box.scrollX;
		record.ref.scrollY = cast box.scrollY;
		ensureWorld(box);
		var anchor = anchorOf(box);
		record.ref.paintRank = box.layerRank;
		record.ref.paintKey = box.paintKey;
		record.ref.anchor = anchor == null ? 0 : anchor.node.nodeId;
		var a = box.wa, b = box.wb, c = box.wc, d = box.wd, tx = box.wtx, ty = box.wty;
		if (anchor != null) {
			// Relative to the anchor: its world transform undone, then the box's.
			ensureWorld(anchor);
			var determinant = anchor.wa * anchor.wd - anchor.wb * anchor.wc;
			if (determinant.abs() >= 0.000001) {
				var inverseA = anchor.wd / determinant, inverseB = -anchor.wb / determinant;
				var inverseC = -anchor.wc / determinant, inverseD = anchor.wa / determinant;
				var inverseTx = -(inverseA * anchor.wtx + inverseC * anchor.wty),
					inverseTy = -(inverseB * anchor.wtx + inverseD * anchor.wty);
				var na = inverseA * a + inverseC * b,
					nb = inverseB * a + inverseD * b,
					nc = inverseA * c + inverseC * d,
					nd = inverseB * c + inverseD * d;
				var ntx = inverseA * tx + inverseC * ty + inverseTx, nty = inverseB * tx + inverseD * ty + inverseTy;
				a = na;
				b = nb;
				c = nc;
				d = nd;
				tx = ntx;
				ty = nty;
			}
		}
		record.ref.placed.a = cast a;
		record.ref.placed.b = cast b;
		record.ref.placed.c = cast c;
		record.ref.placed.d = cast d;
		record.ref.placed.tx = cast tx;
		record.ref.placed.ty = cast ty;
		// Where its clip comes from, not the clip: what it refers to moves or resizes without this record changing.
		var source = clipSourceOf(box);
		record.ref.clipSource = source == null ? 0 : source.node.nodeId;
		return (box.hidden ? NativeKitUI.NkuiLayoutNodeFlags.Hidden.rawValue : 0)
			| (box.visible ? NativeKitUI.NkuiLayoutNodeFlags.Drawn.rawValue : 0)
			| (clippedToSource ? NativeKitUI.NkuiLayoutNodeFlags.ClippedToSource.rawValue : 0);
	}

	/**
	 * `box`'s clip source: the box whose clip it inherits, narrowed by that box's bounds; null for the viewport. A flow
	 * box takes its parent's clip, narrowed when the parent clips, so it refers to the parent then and to the parent's
	 * source otherwise; a floating box refers to its parent when clipped to it (`clippedToSource`: by its bounds on both
	 * axes), else to the viewport. Its clip is then the source's own, narrowed by the source's bounds.
	 */
	function clipSourceOf(box:LayoutBox):Null<LayoutBox> {
		clippedToSource = false;
		var at = box;
		while (true) {
			var parent = at.parentBox;
			if (parent == null) return null;
			var style = at.node.storedStyle;
			if (style.positioning == LayoutPositioning.Absolute) {
				if (!style.clipToParent) return null;
				clippedToSource = true;
				return parent;
			}
			var parentStyle = parent.node.storedStyle;
			if (parentStyle.clipHorizontal || parentStyle.clipVertical) return parent;
			at = parent;
		}
	}

	/** Whether the clip source `clipSourceOf` last found clips by its bounds on both axes. */
	var clippedToSource:Bool = false;

	/** Whether `box` moves its subtree as a whole by its own transform: a scroll container's content, or a transform. */
	static inline function isAnchor(box:LayoutBox):Bool return isAnchorNode(box.node, box.parentBox != null);

	static function isAnchorNode(node:RenderNode, hasParent:Bool):Bool {
		if (node.scroll != null && hasParent) return true;
		var transform = node.storedStyle.transform;
		return transform.a != 1.0 || transform.b != 0.0 || transform.c != 0.0 || transform.d != 1.0
			|| transform.tx != 0.0
			|| transform.ty != 0.0;
	}

	/**
	 * `box`'s anchor: the nearest box above it whose own transform moves its subtree as a whole, a scroll container's
	 * content or a node with a transform; null for the window. A scroll or a transform there leaves what `box` publishes
	 * relative to it as it was.
	 */
	static function anchorOf(box:LayoutBox):Null<LayoutBox> {
		var at = box.parentBox;
		while (at != null) {
			if (isAnchor(at)) return at;
			at = at.parentBox;
		}
		return null;
	}

	/**
	 * Sizes and arranges the subtree at `top`: the whole tree in the viewport, or a placed node's subtree at the `width`
	 * by `height` its placer gave it. With `retain`, a subtree with no change keeps what it had when given the same
	 * size: its widths, text and fitted heights for the same width, its arrangement for the same height too.
	 */
	function layOut(top:LayoutBox, width:Float, height:Float, retain:Bool):Void {
		fitted.truncate(0);
		gatherFitted(top, retain);
		var index = fitted.length - 1;
		while (index >= 0) fitAxis(fitted[index--], true);
		top.width = width >= 0.0 ? width : rootSize(top.node.storedStyle.width, top.fitWidth, top.minWidth,
			viewportWidth);
		widthsAssigned.truncate(0);
		assignWidths(top, retain);
		for (box in widthsAssigned) {
			if (box.text != null) layoutText(box);
			else if (box.measured && box.measuredWidth != box.width) measureContent(box, box.width);
		}
		index = widthsAssigned.length - 1;
		while (index >= 0) fitAxis(widthsAssigned[index--], false);
		top.height = height >= 0.0 ? height : rootSize(top.node.storedStyle.height, top.fitHeight, top.minHeight,
			viewportHeight);
		heightsAssigned.truncate(0);
		assignHeights(top, false);
		index = heightsAssigned.length - 1;
		while (index >= 0) arrange(heightsAssigned[index--]);
		nodesLaidOut += heightsAssigned.length;
		// Placement reaches what this pass sized or arranged.
		for (box in heightsAssigned) {
			box.arrangedStamp = solveStamp;
			stampPath(box);
		}
	}

	/** The boxes whose sizes are fitted again, in tree order: all of them, or with `retain` those in a changed subtree. */
	function gatherFitted(box:LayoutBox, retain:Bool):Void {
		if (retain && !isDirty(box)) return;
		fitted.push(box);
		for (child in box.children) gatherFitted(child, retain);
	}

	/** Assigns widths down from `box`, passing over a subtree with no change given the width it had. */
	function assignWidths(box:LayoutBox, retain:Bool):Void {
		box.widthKept = retain && !isDirty(box) && box.laidOut && box.width == box.lastWidth;
		if (box.widthKept) return;
		assignAxis(box, true);
		widthsAssigned.push(box);
		for (child in box.children) assignWidths(child, retain);
	}

	/** Assigns heights down from `box`: inside a subtree that kept its widths, one given the height it had is kept. */
	function assignHeights(box:LayoutBox, insideKept:Bool):Void {
		var inside = insideKept || box.widthKept;
		if (inside && box.height == box.lastHeight) return;
		assignAxis(box, false);
		heightsAssigned.push(box);
		for (child in box.children) assignHeights(child, inside);
	}

	/** Whether this solve found something changed in `box`'s subtree. */
	inline function isDirty(box:LayoutBox):Bool return box.dirtyStamp == solveStamp;

	/** `node`'s box: on the node when this solver owns its nodes, else by ID; a new one for a node seen first. */
	function boxOf(node:RenderNode):LayoutBox {
		if (ownsNodes) {
			// A node kept across a release still has the box an earlier solver made; this solver makes its own.
			var box = node.layoutBox;
			if (box == null || box.solver != this) {
				box = spareBoxes.pop();
				if (box == null) box = LayoutBox(node);
				box.solver = this;
				node.attachBox(box);
			}
			return box;
		}
		var at = retainedById.get(node.nodeId);
		if (at >= 0) return retainedBoxes[at];
		var box = LayoutBox(node);
		retainedById.set(node.nodeId, retainedBoxes.length);
		retainedBoxes.push(box);
		return box;
	}

	/**
	 * Stamps, for this solve, the nodes checked every solve, each with its ancestors: those sized against an anchor, and
	 * those whose content's version moved. What else changed is on the nodes' marks; the descent passes over the rest
	 * of the tree as it was (ADR 0011, section 6).
	 */
	function markChanges():Void {
		for (box in rechecked) {
			var anchor = box.node.anchor, content = box.node.intrinsicContent;
			if (anchor != null && (anchor.matchAnchor || anchor.limitToRoom)) markNode(box.node);
			else if (content != null && content.getVersion() != box.contentVersion) markNode(box.node);
		}
	}

	/** Appends the nodes with content that the last solve laid out to `out`. */
	internal function contentNodesInto(out:Array<RenderNode>):Void {
		for (box in rechecked) {
			if (box.attached && box.node.intrinsicContent != null) out.push(box.node);
		}
	}

	function markNode(node:RenderNode):Void {
		var at:Null<RenderNode> = node;
		while (at != null) {
			var box = at.layoutBox;
			if (box != null) {
				if (box.changeStamp == solveStamp) return;
				box.changeStamp = solveStamp;
			}
			at = at.parent;
		}
	}

	/** Keeps the boxes checked every solve while they are laid out: those sized against an anchor, and those with content. */
	function keepRechecked():Void {
		var kept = 0;
		for (box in rechecked) {
			var node = box.node, anchor = node.anchor;
			if (box.attached
				&& (node.intrinsicContent != null || (anchor != null && (anchor.matchAnchor || anchor.limitToRoom)))) {
				rechecked[kept++] = box;
			}
			else {
				box.rechecked = false;
			}
		}
		rechecked.truncate(kept);
	}

	function recheck(box:LayoutBox):Void {
		var node = box.node, anchor = node.anchor;
		if (node.intrinsicContent == null && (anchor == null || !(anchor.matchAnchor || anchor.limitToRoom))) return;
		if (!box.rechecked) {
			box.rechecked = true;
			rechecked.push(box);
		}
	}

	/**
	 * Takes `node` into this solve under `parent` and returns its box. A node none of whose marks show a change, with
	 * nothing checked every solve below it, is passed over as it was, its subtree unvisited (ADR 0011, section 4,
	 * stage 4); otherwise what changed in it is found as `collect` did: its marks, its text, its content's version, an
	 * anchor read every solve, and its children, whose box list it builds again.
	 */
	function visit(node:RenderNode, parent:Null<LayoutBox>):LayoutBox {
		var box = boxOf(node);
		if (node.replaced != null) node.settleReplacement();
		var marks = node.marks;
		// Under another parent, it and its subtree inherit anew what they publish of where they paint.
		if (ownsNodes && box.laidOut && box.parentBox != parent && parent != null) {
			node.markPlacement();
			markSubtree(box);
			// It leaves its place in paint order, and is stacked again where its new parent's child list puts it.
			unstackSubtree(box);
		}
		box.parentBox = parent;
		if (!everything && ownsNodes && box.attached && box.laidOut && box.node == node && box.changeStamp != solveStamp
			&& marks & (RenderNode.InputsChanged | RenderNode.ChildrenChanged | RenderNode.ChangedBelow) == 0) {
			return box;
		}
		if (box.seen == solveStamp) throw Exception("Layout node IDs must be unique");
		box.seen = solveStamp;
		var wasAttached = box.attached && box.node == node;
		box.node = node;
		box.attached = true;
		if (ownsNodes && !wasAttached) byId.set(node.nodeId, box);
		box.flowChildren = 0;
		recheck(box);
		if (!box.special && (node.scroll != null || node.anchor != null || node.placer != null)) {
			box.special = true;
			special.push(box);
		}
		var dirty = everything || !box.laidOut
			|| marks & (RenderNode.InputsChanged | RenderNode.ChildrenChanged) != 0;
		if (node.visualKind == LayoutVisualKind.Text) {
			if (measureUnwrapped(box)) dirty = true;
		} else {
			box.text = null;
		}
		var content = node.intrinsicContent;
		var version = content != null ? content.getVersion() : node.measureVersion;
		if (version != box.contentVersion) {
			box.contentVersion = version;
			dirty = true;
		}
		var anchor = node.anchor;
		if (anchor != null && (anchor.matchAnchor || anchor.limitToRoom)) dirty = true;
		var previous = box.children, spare = box.spareChildren;
		var signature = node.children.length, below = false, size = 1;
		// The kept children in its stacking context keep their keys, which must still follow the child order (kept
		// siblings swapped have their keys out of order); the others are stacked after the solve, where the list puts them.
		var keptKey = box.paintKey, floats = 0, lastFlow = 0;
		var sameChildren = signature > 0 && !everything && ownsNodes && wasAttached && box.laidOut
			&& (marks & RenderNode.ChildrenChanged == 0) && previous.length == signature;
		if (sameChildren) {
			var nodeChildren = node.children;
			for (i in 0...signature) {
				var child = nodeChildren[i];
				if (previous[i].node != child || child.replaced != null) {
					sameChildren = false;
					break;
				}
			}
		}
		if (signature == 0) {
			if (previous.length > 0) {
				for (old in previous) {
					if (old.attachStamp != solveStamp) leaving.push(old);
				}
				previous.truncate(0);
			}
		} else if (sameChildren) {
			// Child list is unchanged: update in place without allocating or swapping `spareChildren`.
			signature = box.childSignature;
			var nodeChildren = node.children;
			for (i in 0...nodeChildren.length) {
				var child = nodeChildren[i];
				if (child.storedStyle.positioning != LayoutPositioning.Absolute) box.flowChildren++;
				var childBox = previous[i];
				if (child.marks & (RenderNode.InputsChanged | RenderNode.ChildrenChanged | RenderNode.ChangedBelow) != 0
					|| childBox.changeStamp == solveStamp) {
					childBox = visit(child, box);
				}
				childBox.attachStamp = solveStamp;
				if (childBox.absolute) floats = (floats * 31 + child.nodeId) * 31 + lastFlow;
				else lastFlow = child.nodeId;
				if (!stackingChanged) keptKey = trackChildStacking(childBox, i, keptKey);
				size += childBox.size;
				if (isDirty(childBox)) below = true;
			}
		} else {
			// Only a nonempty previous list needs a second buffer to identify children that left.
			var children = (previous.length == 0
				&& previous != LayoutBox.NoChildren) ? previous : spare ?? [];
			children.truncate(0);
			for (child in node.children) {
				if (child.storedStyle.positioning != LayoutPositioning.Absolute) box.flowChildren++;
				signature = signature * 31 + child.nodeId;
				var childBox:Null<LayoutBox> = null;
				if (!everything && ownsNodes && child.replaced == null
					&& child.marks & (RenderNode.InputsChanged | RenderNode.ChildrenChanged | RenderNode.ChangedBelow)
					== 0) {
					var existing = child.layoutBox;
					if (existing != null && existing.solver == this && existing.attached && existing.laidOut
						&& existing.node == child && existing.parentBox == box && existing.changeStamp != solveStamp) {
						childBox = existing;
					}
				}
				if (childBox == null) childBox = visit(child, box);
				childBox.attachStamp = solveStamp;
				if (childBox.absolute) floats = (floats * 31 + child.nodeId) * 31 + lastFlow;
				else lastFlow = child.nodeId;
				if (!stackingChanged) keptKey = trackChildStacking(childBox, children.length, keptKey);
				children.push(childBox);
				size += childBox.size;
				if (isDirty(childBox)) below = true;
			}
			box.children = children;
			if (previous == LayoutBox.NoChildren) {
				box.spareChildren = null;
			} else if (children != previous) {
				box.spareChildren = previous;
				for (old in previous) {
					if (old.attachStamp != solveStamp) leaving.push(old);
				}
				previous.truncate(0);
			}
		}
		if (signature != box.childSignature) {
			box.childSignature = signature;
			dirty = true;
		}
		// Floating children rank among equal z-indexes by tree order, with each other and with the floating boxes below
		// the flow children before them: a floating child moved among its siblings ranks the contexts again.
		if (floats != box.floatSignature) {
			box.floatSignature = floats;
			stackingChanged = true;
		}
		// What the node passes on to what it paints below it (ADR 0010, section 7): whether it clips, which makes it the
		// clip source below, whether it is visible, floats or is clipped to its parent, and whether it is an anchor. A
		// change there changes the references and flags every record below holds; how much it clips, where it is and its
		// transform do not, as the records refer to it.
		if (ownsNodes) {
			var style = node.storedStyle;
			var passed = (style.clipHorizontal || style.clipVertical ? 1 : 0) | (style.visible ? 2 : 0)
				| (style.positioning == LayoutPositioning.Absolute ? 4 : 0) | (style.clipToParent ? 8 : 0)
				| (isAnchorNode(node, parent != null) ? 16 : 0);
			if (box.laidOut && passed != box.passedOn) markSubtree(box);
			box.passedOn = passed;
		}
		// What hit testing reads of the node, copied as it is laid out. What makes or orders a stacking context changing,
		// or a new one, rebuilds the stacking order; a new box in no new context is stacked where its parent puts it.
		var style = node.storedStyle, absolute = style.positioning == LayoutPositioning.Absolute;
		if (box.stacked ? box.zIndex != style.zIndex || box.absolute != absolute
			|| box.overlay != style.overlay : absolute
			|| parent == null) {
			stackingChanged = true;
		}
		box.id = node.nodeId;
		box.hitSelf = node.hitSelf;
		box.hitChildren = node.hitChildren;
		box.zIndex = style.zIndex;
		box.absolute = absolute;
		box.overlay = style.overlay;
		if (dirty || below) {
			box.dirtyStamp = solveStamp;
			if (node.intrinsicContent != null
				|| (fallbackMeasure != null && node.visualKind == LayoutVisualKind.Custom)) {
				remeasured.push(box);
			}
		}
		box.size = size;
		return box;
	}

	/**
	 * Whether `box`'s node is still in the tree this solve laid out, under a parent this solve did not visit: an old
	 * child list can still name a box that moved since, as a box passes to a node built in another's place with the
	 * children the other had. The nodes decide.
	 */
	function stillLaidOut(box:LayoutBox):Bool {
		var top = rootBox;
		if (!ownsNodes || top == null || box.node.layoutBox != box) return false;
		var at = box.node;
		while (true) {
			var parent = at.parent;
			if (parent == null) return at == top.node;
			at = parent;
		}
	}

	/**
	 * Detaches `box`, a box that left the tree this solve, with what is below it, unless it was attached again elsewhere:
	 * it is no longer laid out, and a lookup by its node's ID no longer finds it.
	 */
	function detach(box:LayoutBox):Void {
		if (box.attachStamp == solveStamp || !box.attached || stillLaidOut(box)) return;
		box.attached = false;
		box.parentBox = null;
		if (ownsNodes && byId.get(box.node.nodeId) == box) byId.remove(box.node.nodeId);
		unstack(box);
		for (child in box.children) detach(child);
		if (!ownsNodes) return;
		// Even a parent kept by its detached node must forget children whose boxes can be rebound.
		var count = box.children.length;
		if (count > 0) box.children.truncate(0);
		box.laidOut = false;
		// A replacement can already own this box. Special and rechecked boxes are still
		// referenced by the solve's work lists, and stacking contexts own their members.
		if (box.node.layoutBox != box || box.special || box.rechecked || box.stacking != null
			|| spareBoxes.length >= MAX_SPARE_BOXES || count > 64) {
			return;
		}
		var savedText = box.textSize;
		if (savedText != null && spareTextSizes.length < MAX_SPARE_TEXT_SIZES) {
			savedText.reset();
			spareTextSizes.push(savedText);
		}
		box.node.releaseBox();
		box.recycle();
		spareBoxes.push(box);
	}

	function rootSize(axis:LayoutAxis, fit:Float, minimum:Float, available:Float):Float {
		return switch axis.sizing {
			case LayoutSizing.Fixed: axis.value;
			case LayoutSizing.Percent: available * axis.value;
			case LayoutSizing.Grow: clamp(available, axis.min, axis.max);
			default: minimum.max(fit.min(available));
		}
	}

	// Text

	function textSize(box:LayoutBox):TextSize {
		var node = box.node;
		var existing = box.textSize;
		var size:TextSize;
		if (existing != null) {
			size = existing;
		} else {
			var recycled = spareTextSizes.pop();
			size = recycled ?? TextSize();
			box.textSize = size;
		}
		var textStyle = node.peekTextStyle(), paragraph = node.peekParagraphStyle();
		if (size.text != node.text || size.fontSize != textStyle.fontSize || size.font != textStyle.font
			|| size.letterSpacing != textStyle.letterSpacing || size.fontWeight != textStyle.fontWeight.value
			|| size.fontStyle != textStyle.fontStyle || size.lineHeight != paragraph.lineHeight
			|| size.wrap != paragraph.wrap || size.alignment != paragraph.alignment
			|| size.direction != paragraph.direction || size.tabWidth != paragraph.tabWidth
			|| size.truncation != node.truncation || !TextRuns.sameShaping(size.runs, node.textRuns)) {
			size.text = node.text;
			size.truncation = node.truncation;
			size.runs = node.textRuns;
			size.fontSize = textStyle.fontSize;
			size.font = textStyle.font;
			size.letterSpacing = textStyle.letterSpacing;
			size.fontWeight = textStyle.fontWeight.value;
			size.fontStyle = textStyle.fontStyle;
			size.lineHeight = paragraph.lineHeight;
			size.wrap = paragraph.wrap;
			size.alignment = paragraph.alignment;
			size.direction = paragraph.direction;
			size.tabWidth = paragraph.tabWidth;
			size.measured = false;
			size.laidOutAt = -1.0;
		} else if (size.runs != node.textRuns) {
			// Only paint changed: the cut text keeps its cut, and its runs take the new paint.
			var runs = node.textRuns;
			size.runs = runs;
			if (size.shown != null) {
				size.shownRuns = runs == null ? null : size.shown.isEmpty() ? runs.emptied()
					: runs.cut(size.shownPrefix, size.shownSuffix, size.shownTotal);
			}
		}
		return size;
	}

	/** The shaping runs `runs` gives measurement, null for none. */
	static inline function shapingOf(runs:Null<TextRuns>):Null<Array<TextShapingRun>>
		return runs == null || runs.shaping.length == 0 ? null : runs.shaping;

	/** Measures a text node's unwrapped text, unless it was measured for the same text and styles; returns whether it was. */
	function measureUnwrapped(box:LayoutBox):Bool {
		var node = box.node;
		var size = textSize(box);
		box.text = size;
		if (size.measured) return false;
		var session = this.session;
		var timing = session != null && session.measureCost;
		var started = timing ? PlatformClock.now() : 0.0;
		if (session == null) {
			size.unwrappedWidth = 0.0;
			size.unwrappedHeight = size.lineHeight ?? 0.0;
			size.unwrappedBaseline = 0.0;
			size.unwrappedHasBaseline = false;
		} else {
			var key = node.text ?? "";
			var head = unwrappedCache.get(key);
			var hit:Null<UnwrappedMeasure> = null;
			var entry = head;
			while (entry != null) {
				if (entry.fontSize == size.fontSize && entry.letterSpacing == size.letterSpacing
					&& entry.fontWeight == size.fontWeight && entry.fontStyle == size.fontStyle
					&& entry.lineHeight == size.lineHeight && entry.font == size.font
					&& entry.direction == size.direction && entry.tabWidth == size.tabWidth
					&& TextRuns.sameShaping(entry.runs, size.runs)) {
					hit = entry;
					break;
				}
				entry = entry.next;
			}
			if (hit != null) {
				size.unwrappedWidth = hit.width;
				size.unwrappedHeight = hit.height;
				size.unwrappedBaseline = hit.baseline;
				size.unwrappedHasBaseline = hit.hasBaseline;
			} else {
				session.measureText(node.text, 0.0, node.peekTextStyle(), node.peekParagraphStyle(), measure,
					shapingOf(size.runs));
				size.unwrappedWidth = measure.width;
				size.unwrappedHeight = measure.height;
				size.unwrappedBaseline = measure.baseline;
				size.unwrappedHasBaseline = measure.hasBaseline;
				if (unwrappedCacheCount >= MAX_UNWRAPPED_CACHE) {
					unwrappedCache.clear();
					unwrappedCacheCount = 0;
					head = null;
				}
				var cached = UnwrappedMeasure(size.fontSize, size.letterSpacing, size.fontWeight, size.fontStyle,
					size.lineHeight, size.font,
					size.direction, size.tabWidth, size.runs, measure.width, measure.height, measure.baseline,
					measure.hasBaseline, head);
				unwrappedCache.set(key, cached);
				unwrappedCacheCount++;
			}
		}
		size.measured = true;
		if (timing) textSeconds += PlatformClock.now() - started;
		return true;
	}

	/** Lays the text out at the width its node gives it, for its height and baseline. */
	function layoutText(box:LayoutBox):Void {
		var node = box.node;
		var style = node.storedStyle;
		var inner = (box.width - style.padding.left - style.padding.right).max(0.0);
		var size = box.text;
		if (size == null) return;
		// At the precision the scene record gives NativeKit, which shapes the text at it.
		box.textWidth = single(style.direction == LayoutDirection.TopToBottom ? inner : size.unwrappedWidth.min(inner));
		if (size.laidOutAt != box.textWidth) {
			var session = this.session;
			var timing = session != null && session.measureCost;
			var started = timing ? PlatformClock.now() : 0.0;
			var before = size.shown;
			if (node.truncation != TextTruncation.None && session != null && node.text != null
				&& size.unwrappedWidth > box.textWidth + 0.5) {
				truncate(node, size, box.textWidth, session);
			}
			else {
				size.shown = null;
				size.shownRuns = null;
			}
			if (session == null || box.textWidth <= 0.0) {
				size.height = size.lineHeight ?? 0.0;
				size.hasBaseline = false;
				size.baseline = 0.0;
			} else if (canReuseUnwrapped(size, box.textWidth)) {
				size.height = size.unwrappedHeight;
				size.hasBaseline = size.unwrappedHasBaseline;
				size.baseline = size.unwrappedBaseline;
			} else {
				var shown = size.shown != null;
				session.measureText(shown ? size.shown : node.text, box.textWidth, node.peekTextStyle(),
					node.peekParagraphStyle(), measure, shapingOf(shown ? size.shownRuns : size.runs));
				size.height = measure.height;
				size.hasBaseline = measure.hasBaseline;
				size.baseline = measure.baseline;
			}
			size.laidOutAt = box.textWidth;
			size.revision++;
			if (timing) textSeconds += PlatformClock.now() - started;
			if (size.shown != before && ownsNodes) node.markPlacement();
		}
		box.textHeight = size.height;
	}

	/** Whether `size`'s unwrapped measurement has the same height and baseline as laying it out at `textWidth`. */
	static function canReuseUnwrapped(size:TextSize, textWidth:Float):Bool {
		if (textWidth <= 0.0 || size.shown != null || !size.measured) return false;
		if (size.wrap != TextWrap.None && size.unwrappedWidth > textWidth) return false;
		if (size.alignment != null && size.alignment != TextAlignment.Start) return false;
		var text = size.text;
		if (text == null || text.isEmpty()) return true;
		if (text.contains("\n") || text.contains("\r")) return false;
		return !(size.tabWidth > 0 && text.contains("\t"));
	}

	/**
	 * Sets `size`'s shown text to the longest cut of `node`'s text, with an ellipsis where it is cut, no wider than
	 * `width` unwrapped: its start, or its start and end around the middle; empty when not even the ellipsis fits. Its
	 * runs are cut with it, each keeping its style up to the ellipsis, which takes the style of the run it follows.
	 */
	function truncate(node:RenderNode, size:TextSize, width:Float, session:LayoutSession):Void {
		var textStyle = node.peekTextStyle(), paragraph = node.peekParagraphStyle();
		var runs = node.textRuns;
		var middle = node.truncation == TextTruncation.Middle;
		var text = node.text;
		var positions:Array<std.text.TextIndex> = [];
		for (index in text.indices())
			positions.push(index);
		var end = text.endIndex();
		positions.push(end);
		var total = positions.length - 1;
		inline function prefixOf(count:Int):Int
			return middle ? (count + 1) >> 1 : count;
		function fits(count:Int):Bool {
			var prefix = prefixOf(count), suffixStart = total - (count - prefixOf(count));
			var candidate = text.slice(positions[0], positions[prefix]) + Ellipsis + text.slice(positions[suffixStart],
				end);
			var cutRuns = runs;
			session.measureText(candidate, 0.0, textStyle, paragraph, measure,
				cutRuns == null ? null : shapingOf(cutRuns.cut(prefix, suffixStart, total)));
			return measure.width <= width;
		}
		size.shownTotal = total;
		if (!fits(0)) {
			size.shown = "";
			size.shownRuns = runs?.emptied();
			size.shownPrefix = 0;
			size.shownSuffix = total;
			return;
		}
		var low = 0, high = total;
		while (low < high) {
			var count = (low + high + 1) >> 1;
			if (fits(count)) low = count;
			else high = count - 1;
		}
		var prefix = prefixOf(low), suffixStart = total - (low - prefix);
		size.shown = text.slice(positions[0], positions[prefix]) + Ellipsis + text.slice(positions[suffixStart], end);
		size.shownRuns = runs?.cut(prefix, suffixStart, total);
		size.shownPrefix = prefix;
		size.shownSuffix = suffixStart;
	}

	static inline final Ellipsis:String = "…";

	// Custom content

	/** Measures a node's content, unconstrained by its parent, or at exactly `width` when it is positive. */
	function measureContent(box:LayoutBox, width:Float):Void {
		var node = box.node;
		box.measured = false;
		if (node.visualKind == LayoutVisualKind.Text) return;
		var content = node.intrinsicContent;
		var fallback = this.fallbackMeasure;
		if (content == null && (fallback == null || node.visualKind != LayoutVisualKind.Custom)) return;
		var style = node.storedStyle;
		// Unconstrained by a parent, content is still bounded by the viewport, so content that takes all the room it is
		// given reports a width it can have.
		var minWidth = width >= 0.0 ? width : limit(style.width, true, viewportWidth);
		var maxWidth = width >= 0.0 ? width : limit(style.width, false, viewportWidth);
		var minHeight = limit(style.height, true, viewportHeight);
		var maxHeight = limit(style.height, false, viewportHeight);
		var version = content != null ? content.getVersion() : node.measureVersion;
		var cached = box.contentMeasures;
		if (cached == null) {
			cached = ContentMeasures();
			box.contentMeasures = cached;
		}
		measureRequests++;
		var activeFallback = content == null ? fallback : null;
		var result = cached.find(content, activeFallback, version, minWidth, maxWidth, minHeight, maxHeight);
		if (result != null) {
			measureHits++;
		}
		else {
			measureCalls++;
			var constraints = LayoutMeasureConstraints(minWidth, maxWidth, minHeight, maxHeight);
			if (content != null) result = content.measure(constraints);
			else if (fallback != null) result = fallback(node.nodeId, constraints);
			if (result != null) cached.keep(content, activeFallback, version, constraints, result);
		}
		if (result == null || !(result.width >= 0.0) || !(result.height >= 0.0) || !result.width.isFinite()
			|| !result.height.isFinite()) {
			return;
		}
		box.measured = true;
		box.measuredWidth = clampRange(result.width, minWidth, maxWidth);
		box.measuredHeight = clampRange(result.height, minHeight, maxHeight);
		box.contentBaseline = result.baseline;
		box.contentHasBaseline = result.hasBaseline;
	}

	/** An axis's least or greatest size for measuring content, no greater than `available` unless it is fixed. */
	static function limit(axis:LayoutAxis, minimum:Bool, available:Float):Float {
		var least = axis.min.max(0.0).min(available);
		return switch axis.sizing {
			case LayoutSizing.Fixed: axis.value;
			case LayoutSizing.Percent: minimum ? 0.0 : available;
			default: minimum ? least : axis.max > 0.0 ? axis.max.min(available).max(least) : available;
		}
	}

	static inline function clampRange(value:Float, minimum:Float, maximum:Float):Float {
		return value.max(minimum).min(maximum);
	}

	// Sizes

	/** The gap between `node`'s children along `horizontal`: its column or row gap, else its child gap. */
	internal static inline function gapAlong(node:RenderNode, horizontal:Bool):Float {
		// Read in place: a copy of the style passed on would box it.
		var gap = horizontal ? node.storedStyle.columnGap : node.storedStyle.rowGap;
		return gap != 0.0 ? gap : node.storedStyle.childGap;
	}

	function fitAxis(box:LayoutBox, horizontal:Bool):Void {
		var node = box.node;
		var style = node.storedStyle;
		var axis = horizontal ? style.width : style.height;
		var main = horizontal == (style.direction == LayoutDirection.LeftToRight);
		var wraps = style.wrapMode == LayoutWrapMode.Wrap;
		var padding = horizontal ? style.padding.left + style.padding.right : style.padding.top + style.padding.bottom;
		var content = 0.0, minimum = 0.0;
		var grid = style.grid;
		if (grid == null) box.grid = null;
		if (grid != null) {
			var layout = box.grid;
			if (layout == null) {
				layout = GridLayout();
				box.grid = layout;
			}
			layout.fit(box, horizontal);
			var tracks = horizontal ? layout.columns : layout.rows;
			content = tracks.content;
			minimum = tracks.minimum;
		} else if (wraps && !main && !horizontal) {
			// Wrapped lines stack across the flow; their breaks are known once widths are.
			content = wrappedCross(box);
			minimum = content;
		} else {
			for (childBox in box.children) {
				if (childBox.node.storedStyle.positioning != LayoutPositioning.Absolute) {
					var size = horizontal ? childBox.fitWidth : childBox.fitHeight;
					var least = horizontal ? childBox.minWidth : childBox.minHeight;
					if (main) {
						content += size;
						if (!wraps) minimum += least;
						else if (least > minimum) minimum = least;
					} else {
						if (size > content) content = size;
						if (least > minimum) minimum = least;
					}
				}
			}
			if (main && box.flowChildren > 1) {
				var gaps = gapAlong(box.node, horizontal) * (box.flowChildren - 1);
				content += gaps;
				if (!wraps) minimum += gaps;
			}
		}
		var text = box.text;
		if (text != null) {
			var size = horizontal ? text.unwrappedWidth : box.textHeight;
			if (size > content) content = size;
			// Text may wrap narrower, so it has no width minimum, but its lines need their height.
			if (!horizontal && size > minimum) minimum = size;
		}
		if (box.measured) {
			var size = horizontal ? box.measuredWidth : box.measuredHeight;
			if (size > content) content = size;
		}
		if (!horizontal && style.aspectRatio > 0.0 && box.width > 0.0) content = box.width / style.aspectRatio;
		// A node that clips an axis can be smaller than its content there, which it scrolls or hides.
		if (horizontal ? style.clipHorizontal : style.clipVertical) minimum = 0.0;
		content += padding;
		minimum += padding;
		var fit:Float, least:Float;
		switch axis.sizing {
			case LayoutSizing.Fixed:
				fit = least = axis.value;
			case LayoutSizing.Percent:
				// It brings its content to a parent that fits it, then takes its share of the size that gives, as a
				// percentage of an auto-sized box does in CSS; it can be made smaller, so it adds no minimum.
				fit = clamp(content, axis.min, axis.max);
				least = 0.0;
			default:
				fit = clamp(content, axis.min, axis.max);
				least = clamp(minimum, axis.min, axis.max);
		}
		if (horizontal) {
			box.fitWidth = fit;
			box.minWidth = least;
		} else {
			box.fitHeight = fit;
			box.minHeight = least;
		}
	}

	function assignAxis(box:LayoutBox, horizontal:Bool):Void {
		var node = box.node;
		if (node.children.length == 0) return;
		var style = node.storedStyle;
		var main = horizontal == (style.direction == LayoutDirection.LeftToRight);
		var outer = horizontal ? box.width : box.height;
		var inner = (horizontal ? box.width - style.padding.left - style.padding.right : box.height
			- style.padding.top - style.padding.bottom).max(0.0);
		var clips = horizontal ? style.clipHorizontal : style.clipVertical;
		var grid = box.grid;
		if (grid != null) {
			grid.assign(box, horizontal, inner, outer, clips);
			return;
		}
		var used = 0.0, weights = 0.0, belowMinimum = false;
		for (childBox in box.children) {
			var childStyle = childBox.node.storedStyle;
			var axis = horizontal ? childStyle.width : childStyle.height;
			var fit = horizontal ? childBox.fitWidth : childBox.fitHeight;
			var least = horizontal ? childBox.minWidth : childBox.minHeight;
			var size:Float;
			if (childStyle.positioning == LayoutPositioning.Absolute) {
				// An absolute node is sized against its parent's whole box, as it is placed against it.
				size = switch axis.sizing {
					case LayoutSizing.Fixed: axis.value;
					case LayoutSizing.Percent: outer * axis.value;
					case LayoutSizing.Grow: clamp(outer, axis.min, axis.max);
					default: fit;
				}
			} else if (!main) {
				// Across the flow a child is kept inside, down to its minimum, unless the parent scrolls there.
				var room = clips ? inner.max(fit) : inner;
				size = switch axis.sizing {
					case LayoutSizing.Fixed: axis.value;
					case LayoutSizing.Percent: inner * axis.value;
					case LayoutSizing.Grow: least.max(axis.max > 0.0 ? room.min(axis.max) : room);
					default: least.max(fit.min(room));
				}
			} else {
				size = switch axis.sizing {
					case LayoutSizing.Percent: inner * axis.value;
					// A grow axis's value is its basis: where it starts, within its maximum; `grow` keeps it to its minimum.
					case LayoutSizing.Grow if (axis.value >= 0.0): axis.max > 0.0
						? axis.value.min(axis.max) : axis.value;
					default: fit;
				}
				childBox.growHeld = false;
				if (axis.sizing == LayoutSizing.Grow && axis.value >= 0.0 && size < least) belowMinimum = true;
				used += size;
				if (axis.sizing == LayoutSizing.Grow && axis.growWeight > 0.0 && (axis.max <= 0.0 || size < axis.max))
					weights += axis.growWeight;
			}
			if (horizontal) childBox.width = size;
			else childBox.height = size;
		}
		if (!main || box.flowChildren == 0) return;
		if (style.wrapMode == LayoutWrapMode.Wrap) {
			breakLines(box, horizontal, inner);
			return;
		}
		var remaining = inner - used - gapAlong(box.node, horizontal) * (box.flowChildren - 1);
		if (belowMinimum || (remaining > 0.01 && weights > 0.0))
			remaining = grow(box, horizontal, remaining, weights, 0, box.children.length);
		if (remaining < -0.01 && !clips) shrink(box, horizontal, -remaining);
	}

	/**
	 * Shares `remaining` among the growing flow children in `box.children[start...end]` by weight, up to their maximums,
	 * and returns what is left. A child that started from a basis and whose share would leave it below its minimum takes
	 * the minimum and shares no further, as CSS freezes a flex item at its minimum, so the others share less.
	 */
	function grow(box:LayoutBox, horizontal:Bool, remaining:Float, weights:Float, start:Int, end:Int):Float {
		var children = box.children;
		var held = true;
		while (held) {
			held = false;
			var share = remaining > 0.0 && weights > 0.0 ? remaining / weights : 0.0;
			for (i in start...end) {
				var childBox = children[i];
				var childStyle = childBox.node.storedStyle;
				var axis = horizontal ? childStyle.width : childStyle.height;
				if (childStyle.positioning == LayoutPositioning.Absolute || axis.sizing != LayoutSizing.Grow
					|| axis.value < 0.0 || childBox.growHeld) {
					continue;
				}
				var size = horizontal ? childBox.width : childBox.height;
				var least = horizontal ? childBox.minWidth : childBox.minHeight;
				if (size + share * axis.growWeight >= least - 0.01) continue;
				childBox.growHeld = true;
				held = true;
				if (axis.growWeight > 0.0 && (axis.max <= 0.0 || size < axis.max)) weights -= axis.growWeight;
				remaining -= least - size;
				if (horizontal) childBox.width = least;
				else childBox.height = least;
			}
		}
		while (remaining > 0.01 && weights > 0.0) {
			var share = remaining / weights, given = 0.0, capped = 0.0;
			for (i in start...end) {
				var childBox = children[i];
				var childStyle = childBox.node.storedStyle;
				var axis = horizontal ? childStyle.width : childStyle.height;
				if (childStyle.positioning != LayoutPositioning.Absolute && axis.sizing == LayoutSizing.Grow
					&& !childBox.growHeld) {
					var size = horizontal ? childBox.width : childBox.height;
					if (axis.max <= 0.0 || size < axis.max) {
						var next = size + share * axis.growWeight;
						if (axis.max > 0.0 && next >= axis.max) {
							next = axis.max;
							capped += axis.growWeight;
						}
						given += next - size;
						if (horizontal) childBox.width = next;
						else childBox.height = next;
					}
				}
			}
			remaining -= given;
			if (capped == 0.0) break;
			weights -= capped;
		}
		return remaining;
	}

	function trackChildStacking(childBox:LayoutBox, index:Int, keptKey:Int):Int {
		if (!childBox.stacked) {
			addedBoxes.push(childBox);
			addedIndices.push(index);
		} else if (!childBox.absolute) {
			if (childBox.paintKey <= keptKey) {
				unstackSubtree(childBox);
				if (!stackingChanged) {
					addedBoxes.push(childBox);
					addedIndices.push(index);
				}
			} else {
				return childBox.paintKey;
			}
		}
		return keptKey;
	}

	/** Takes `excess` from the largest shrinkable flow children first, each down to its minimum. */
	function shrink(box:LayoutBox, horizontal:Bool, excess:Float):Void {
		var rounds = 0;
		while (excess > 0.01 && rounds++ < 64) {
			var largest = 0.0, second = 0.0, sharing = 0;
			for (childBox in box.children) {
				if (shrinkable(childBox, horizontal)) {
					var size = horizontal ? childBox.width : childBox.height;
					if (size > largest + 0.01) {
						second = largest;
						largest = size;
						sharing = 1;
					} else if ((size - largest).abs() <= 0.01) sharing++;
					else if (size > second) second = size;
				}
			}
			if (sharing == 0) return;
			var cut = (excess / sharing).min(largest - second);
			if (cut <= 0.0) cut = excess / sharing;
			var taken = 0.0;
			for (childBox in box.children) {
				if (shrinkable(childBox, horizontal)) {
					var size = horizontal ? childBox.width : childBox.height;
					if ((size - largest).abs() <= 0.01) {
						var least = horizontal ? childBox.minWidth : childBox.minHeight;
						var next = least.max(size - cut);
						taken += size - next;
						if (horizontal) childBox.width = next;
						else childBox.height = next;
					}
				}
			}
			if (taken <= 0.0) return;
			excess -= taken;
		}
	}

	static function shrinkable(box:LayoutBox, horizontal:Bool):Bool {
		var style = box.node.storedStyle;
		if (style.positioning == LayoutPositioning.Absolute) return false;
		var axis = horizontal ? style.width : style.height;
		var size = horizontal ? box.width : box.height;
		var least = horizontal ? box.minWidth : box.minHeight;
		return (axis.sizing == LayoutSizing.Fit || axis.sizing == LayoutSizing.Grow) && size > least + 0.01;
	}

	/** Breaks a wrapping node's flow children into lines that fit `available`, then grows each line's children. */
	function breakLines(box:LayoutBox, horizontal:Bool, available:Float):Void {
		var node = box.node;
		var gap = gapAlong(node, horizontal);
		var children = box.children;
		var line = -1, lineStart = 0, lineSize = 0.0, lineUsed = 0.0, lineWeights = 0.0, lineCount = 0;
		var lineBelow = false;
		for (i in 0...children.length) {
			var childBox = children[i];
			var childStyle = childBox.node.storedStyle;
			if (childStyle.positioning != LayoutPositioning.Absolute) {
				var size = horizontal ? childBox.width : childBox.height;
				// A child that starts from a basis breaks lines at no less than its minimum, as it is laid out.
				var axis = horizontal ? childStyle.width : childStyle.height;
				var basis = axis.sizing == LayoutSizing.Grow && axis.value >= 0.0;
				var extent = basis ? size.max(horizontal ? childBox.minWidth : childBox.minHeight) : size;
				if (line < 0 || (lineCount > 0 && lineSize + gap + extent > available)) {
					if (line >= 0) {
						var remaining = available - lineUsed - gap * (lineCount - 1);
						if (lineBelow || (remaining > 0.01 && lineWeights > 0.0))
							grow(box, horizontal, remaining, lineWeights, lineStart, i);
					}
					line++;
					lineStart = i;
					lineSize = 0.0;
					lineUsed = 0.0;
					lineWeights = 0.0;
					lineCount = 0;
					lineBelow = false;
				}
				lineSize += (lineCount > 0 ? gap : 0.0) + extent;
				lineUsed += size;
				if (extent > size) lineBelow = true;
				if (axis.sizing == LayoutSizing.Grow && axis.growWeight > 0.0
					&& (axis.max <= 0.0 || size < axis.max)) {
					lineWeights += axis.growWeight;
				}
				lineCount++;
				childBox.line = line;
			}
		}
		if (line >= 0) {
			var remaining = available - lineUsed - gap * (lineCount - 1);
			if (lineBelow || (remaining > 0.01 && lineWeights > 0.0))
				grow(box, horizontal, remaining, lineWeights, lineStart, children.length);
		}
		box.lines = line + 1;
	}

	/** The extent across the flow of a wrapping node's lines, stacked with their gaps. */
	function wrappedCross(box:LayoutBox):Float {
		var style = box.node.storedStyle;
		var horizontal = style.direction == LayoutDirection.LeftToRight;
		var crossGap = gapAlong(box.node, !horizontal);
		var total = 0.0, currentLine = -1, currentCross = 0.0;
		for (childBox in box.children) {
			if (childBox.node.storedStyle.positioning != LayoutPositioning.Absolute) {
				if (childBox.line != currentLine) {
					if (currentLine >= 0) total += currentCross + crossGap;
					currentLine = childBox.line;
					currentCross = 0.0;
				}
				var size = horizontal ? childBox.fitHeight : childBox.fitWidth;
				if (size > currentCross) currentCross = size;
			}
		}
		if (currentLine >= 0) total += currentCross;
		return total;
	}

	// Positions

	/**
	 * Places a node's flow children relative to its own origin, and its text, and finds its baseline. Children are
	 * arranged before their parent, so a parent aligns its children by baselines that are already known.
	 */
	function arrange(box:LayoutBox):Void {
		var node = box.node;
		var style = node.storedStyle;
		var horizontal = style.direction == LayoutDirection.LeftToRight;
		var innerWidth = (box.width - style.padding.left - style.padding.right).max(0.0);
		var innerHeight = (box.height - style.padding.top - style.padding.bottom).max(0.0);
		box.hasBaseline = false;
		box.baseline = 0.0;
		var text = box.text;
		if (text != null) {
			var freeWidth = (innerWidth - box.textWidth).max(0.0);
			var freeHeight = (innerHeight - box.textHeight).max(0.0);
			box.textX = style.padding.left
				+ (horizontal ? distribute(style.childDistribution, 1, freeWidth).leading : 0.0);
			box.textY = style.padding.top
				+ (horizontal ? alignY(style.childAlignY, freeHeight) : distribute(style.childDistribution, 1,
				freeHeight).leading);
			if (text.hasBaseline) {
				box.hasBaseline = true;
				box.baseline = box.textY + text.baseline;
			}
		} else {
			box.textX = 0.0;
			box.textY = 0.0;
			box.textWidth = 0.0;
			box.textHeight = 0.0;
			if (box.measured && box.contentHasBaseline && box.contentBaseline >= 0.0
				&& box.contentBaseline <= box.height) {
				box.hasBaseline = true;
				box.baseline = box.contentBaseline;
			}
		}
		box.ownBaseline = box.hasBaseline;
		if (node.children.length == 0) return;
		var grid = box.grid;
		if (grid != null) {
			grid.arrange(box);
			return;
		}
		if (style.wrapMode == LayoutWrapMode.Wrap) arrangeLines(box, innerWidth, innerHeight);
		else arrangeFlow(box, horizontal, innerWidth, innerHeight);
		// A node with one child and no baseline of its own takes the child's, so rows align through wrappers.
		if (!box.hasBaseline && node.children.length == 1 && box.flowChildren == 1) {
			var childBox = box.children[0];
			if (childBox.hasBaseline) {
				box.hasBaseline = true;
				box.baseline = childBox.relY + childBox.baseline;
			}
		}
	}

	function arrangeFlow(box:LayoutBox, horizontal:Bool, innerWidth:Float, innerHeight:Float):Void {
		var node = box.node;
		var style = node.storedStyle;
		var used = 0.0, baseline = 0.0;
		for (childBox in box.children) {
			if (childBox.node.storedStyle.positioning != LayoutPositioning.Absolute) {
				used += horizontal ? childBox.width : childBox.height;
				if (horizontal
					&& alignmentY(childBox.node.storedStyle.alignSelfY, style.childAlignY) == LayoutAlignmentY.Baseline)
					{
					baseline = baseline.max(childBox.hasBaseline ? childBox.baseline : childBox.height);
				}
			}
		}
		var flow = box.flowChildren;
		var gap = gapAlong(box.node, horizontal);
		if (flow > 1) used += gap * (flow - 1);
		var spread = distribute(style.childDistribution, flow,
			((horizontal ? innerWidth : innerHeight) - used).max(0.0));
		var cursor = spread.leading;
		gap += spread.gap;
		for (childBox in box.children) {
			var childStyle = childBox.node.storedStyle;
			if (childStyle.positioning == LayoutPositioning.Absolute) {
				childBox.relX = childStyle.positionX;
				childBox.relY = childStyle.positionY;
			} else if (horizontal) {
				childBox.relX = style.padding.left + cursor;
				var align = alignmentY(childStyle.alignSelfY, style.childAlignY);
				childBox.relY = style.padding.top
					+ (align == LayoutAlignmentY.Baseline
					? baseline - (childBox.hasBaseline ? childBox.baseline : childBox.height) : alignY(align,
					innerHeight - childBox.height));
				cursor += childBox.width + gap;
			} else {
				childBox.relY = style.padding.top + cursor;
				childBox.relX = style.padding.left
					+ alignX(alignmentX(childStyle.alignSelfY, style.childAlignX), innerWidth - childBox.width);
				cursor += childBox.height + gap;
			}
		}
	}

	function arrangeLines(box:LayoutBox, innerWidth:Float, innerHeight:Float):Void {
		var node = box.node;
		var style = node.storedStyle;
		var horizontal = style.direction == LayoutDirection.LeftToRight;
		var mainGap = gapAlong(box.node, horizontal), crossGap = gapAlong(box.node, !horizontal);
		var children = box.children;
		var total = 0.0, currentLine = -1, currentCross = 0.0, lines = 0;
		for (childBox in children) {
			var childStyle = childBox.node.storedStyle;
			if (childStyle.positioning == LayoutPositioning.Absolute) {
				childBox.relX = childStyle.positionX;
				childBox.relY = childStyle.positionY;
			} else {
				if (childBox.line != currentLine) {
					if (currentLine >= 0) total += currentCross + crossGap;
					currentLine = childBox.line;
					currentCross = 0.0;
					lines++;
				}
				var size = horizontal ? childBox.height : childBox.width;
				if (size > currentCross) currentCross = size;
			}
		}
		if (currentLine >= 0) total += currentCross;
		var lineSpread = distribute(style.lineDistribution, lines,
			((horizontal ? innerHeight : innerWidth) - total).max(0.0));
		var crossOffset = lineSpread.leading, lineGap = crossGap + lineSpread.gap;
		var i = 0;
		while (i < children.length) {
			if (children[i].node.storedStyle.positioning == LayoutPositioning.Absolute) {
				i++;
				continue;
			}
			var each = children[i].line;
			var cross = 0.0, used = 0.0, members = 0, baseline = 0.0;
			var j = i;
			while (j < children.length) {
				var childBox = children[j];
				var childStyle = childBox.node.storedStyle;
				if (childStyle.positioning != LayoutPositioning.Absolute) {
					if (childBox.line != each) break;
					var crossSize = horizontal ? childBox.height : childBox.width;
					if (crossSize > cross) cross = crossSize;
					used += (members > 0 ? mainGap : 0.0) + (horizontal ? childBox.width : childBox.height);
					if (horizontal && alignmentY(childStyle.alignSelfY, style.childAlignY) == LayoutAlignmentY.Baseline)
						baseline = baseline.max(childBox.hasBaseline ? childBox.baseline : childBox.height);
					members++;
				}
				j++;
			}
			var spread = distribute(style.childDistribution, members,
				((horizontal ? innerWidth : innerHeight) - used).max(0.0));
			var cursor = spread.leading, gap = mainGap + spread.gap;
			for (k in i...j) {
				var childBox = children[k];
				var childStyle = childBox.node.storedStyle;
				if (childStyle.positioning != LayoutPositioning.Absolute) {
					if (horizontal) {
						childBox.relX = style.padding.left + cursor;
						var align = alignmentY(childStyle.alignSelfY, style.childAlignY);
						childBox.relY = style.padding.top + crossOffset
							+ (align == LayoutAlignmentY.Baseline
							? baseline - (childBox.hasBaseline ? childBox.baseline : childBox.height) : alignY(align,
							cross - childBox.height));
						cursor += childBox.width + gap;
					} else {
						childBox.relY = style.padding.top + cursor;
						childBox.relX = style.padding.left + crossOffset
							+ alignX(alignmentX(childStyle.alignSelfY, style.childAlignX), cross - childBox.width);
						cursor += childBox.height + gap;
					}
				}
			}
			crossOffset += cross + lineGap;
			i = j;
		}
	}

	/** The boxes placed every solve whatever changed, as they read what may move without a mark: scroll, placers, anchors. */
	final special:Array<LayoutBox> = [];

	/** Stamps `box` and its ancestors as reached by this solve's placement. */
	function stampPath(box:LayoutBox):Void {
		var at = box;
		while (at.visitStamp != solveStamp) {
			at.visitStamp = solveStamp;
			var parent = at.parentBox;
			if (parent == null) break;
			at = parent;
		}
	}

	/**
	 * Places the box at `index` and the boxes below it that can have moved (ADR 0011, section 4): with `all`, or when it
	 * moved, became hidden or shown, or arranged its children, every child; else the children a layout pass sized or
	 * arranged, those in a changed subtree, and the paths to the boxes placed every solve. A box placed differently
	 * from before is marked placed, for the encoder and hit testing. Placer subtrees wait for `placedLater`.
	 */
	function placeTree(box:LayoutBox, all:Bool):Void {
		var x = box.layoutX, y = box.layoutY, hidden = box.hidden;
		placeBox(box);
		var moved = all || !box.laidOut || box.layoutX != x || box.layoutY != y || box.hidden != hidden
			|| box.arrangedStamp == solveStamp;
		box.laidOut = true;
		for (childBox in box.children) {
			if (childBox.node.placer != null && childBox.node.storedStyle.positioning == LayoutPositioning.Absolute)
				placedLater.push(childBox);
			else if (moved || childBox.visitStamp == solveStamp || isDirty(childBox)) placeTree(childBox, all);
		}
	}

	/** Places a placed node's whole subtree, after the rest of the tree. */
	function placeSubtree(box:LayoutBox):Void {
		placeBox(box);
		box.laidOut = true;
		for (child in box.children) placeSubtree(child);
	}

	/** Places one box, and marks it placed when its geometry or shown text differ from what it last published. */
	function placeBox(box:LayoutBox):Void {
		place(box);
		var placed = box.placed;
		if (!box.laidOut || placed == null || !placed.matches(box)) {
			if (placed == null) placed = PlacedGeometry();
			placed.take(box);
			box.placed = placed;
			if (ownsNodes) box.node.markPlacement();
			placementChanges++;
		}
	}

	function markSubtree(box:LayoutBox):Void {
		for (child in box.children) {
			child.node.markPlacement();
			markSubtree(child);
		}
	}

	/**
	 * Turns positions relative to the parent into layout coordinates, and places anchored nodes. Parents are placed
	 * before their children, and a referenced node before the node anchored to it, so each placement reads final bounds.
	 */
	function place(box:LayoutBox):Void {
		var placer = box.node.placer;
		var parent = box.parentBox;
		box.hidden = parent != null && parent.hidden;
		box.layoutX = box.relX;
		box.layoutY = box.relY;
		if (placer != null && parent != null && box.node.storedStyle.positioning == LayoutPositioning.Absolute) {
			placement.x = 0.0;
			placement.y = 0.0;
			placement.width = 0.0;
			placement.height = 0.0;
			placement.shown = true;
			placer.place(single(parent.width), single(parent.height), placement);
			if (!placement.shown) box.hidden = true;
			if (placement.width != box.width || placement.height != box.height)
				layOut(box, placement.width.max(0.0), placement.height.max(0.0), false);
			box.layoutX = placement.x;
			box.layoutY = placement.y;
		} else if (parent != null && box.node.hasTextRange()) placeOverText(box, parent);
		if (parent != null) {
			// From the parent's own unsnapped position, so a child flush with an edge of its parent snaps to that edge.
			box.layoutX += parent.layoutX;
			box.layoutY += parent.layoutY;
		}
		settleOutputs(box);
		box.scrollX = 0.0;
		box.scrollY = 0.0;
		var scroll = box.node.scroll;
		if (scroll != null && parent != null) {
			// The content's extent: its own size, or as far as its children reach past it; they are still relative to it.
			var style = box.node.storedStyle;
			var right = single(box.width), bottom = single(box.height);
			for (childBox in box.children) {
				right = right.max(childBox.relX - style.padding.left + single(childBox.width));
				bottom = bottom.max(childBox.relY - style.padding.top + single(childBox.height));
			}
			locatingIn = box;
			try {
				scroll.settle(single(parent.width), single(parent.height), right, bottom, locator);
			} catch (error:Exception) {
				locatingIn = null;
				throw error;
			}
			locatingIn = null;
			// The controller keeps its precise offset; the content is drawn at it on the pixel grid.
			box.scrollX = single(snap(scroll.scrollX()));
			box.scrollY = single(snap(scroll.scrollY()));
		}
		box.composeLocal();
		box.worldEpoch = -1;
		var anchor = box.node.anchor;
		if (anchor != null) placeAnchored(box, anchor);
	}

	/**
	 * Places a box laid over a range of its parent's text (`RenderNode.setTextRange`) at the box the range covers where
	 * the parent shows it, relative to the parent, and keeps the range's rectangles for hit testing; hides it when the
	 * parent shows none of the range, as when a truncation cuts it out. The rectangles are found again only when the
	 * parent's text is laid out again or the range changes.
	 */
	function placeOverText(box:LayoutBox, parent:LayoutBox):Void {
		var node = box.node, size = parent.text;
		var rects = box.rangeRects;
		if (rects == null) {
			rects = [];
			box.rangeRects = rects;
		}
		if (size == null) {
			rects.truncate(0);
			box.rangeOf = null;
		} else if (box.rangeOf != size || box.rangeRevision != size.revision || box.rangeStart != node.textRangeStart
			|| box.rangeEnd != node.textRangeEnd) {
			box.rangeOf = size;
			box.rangeRevision = size.revision;
			box.rangeStart = node.textRangeStart;
			box.rangeEnd = node.textRangeEnd;
			var shown = size.shown;
			var start = shown == null ? node.textRangeStart : shownOffset(size, node.textRangeStart, false);
			var end = shown == null ? node.textRangeEnd : shownOffset(size, node.textRangeEnd, true);
			var session = this.session;
			if (session == null || end <= start || parent.textWidth <= 0.0) {
				rects.truncate(0);
			}
			else {
				var owner = parent.node;
				session.textRangeRects(shown ?? owner.text, parent.textWidth, owner.peekTextStyle(),
					owner.peekParagraphStyle(), shapingOf(shown == null ? size.runs : size.shownRuns), start, end,
					rects);
			}
		}
		if (rects.length == 0) {
			box.hidden = true;
			box.layoutX = parent.textX;
			box.layoutY = parent.textY;
			if (box.width != 0.0 || box.height != 0.0) layOut(box, 0.0, 0.0, false);
			return;
		}
		var left = rects[0], top = rects[1], right = left + rects[2], bottom = top + rects[3];
		var index = 4;
		while (index < rects.length) {
			left = left.min(rects[index]);
			top = top.min(rects[index + 1]);
			right = right.max(rects[index] + rects[index + 2]);
			bottom = bottom.max(rects[index + 1] + rects[index + 3]);
			index += 4;
		}
		box.rangeLeft = left;
		box.rangeTop = top;
		box.layoutX = parent.textX + left;
		box.layoutY = parent.textY + top;
		if (right - left != box.width || bottom - top != box.height) layOut(box, right - left, bottom - top, false);
	}

	/**
	 * Where a range from `offset` (an `end` of one when `end`) of a text falls in the cut text shown of it: unchanged
	 * before the cut and moved past the ellipsis after it, while within it a start moves past the ellipsis and an end
	 * back before it, so a range the cut takes whole is left empty, and one that runs over it covers the ellipsis.
	 */
	static function shownOffset(size:TextSize, offset:Int, end:Bool):Int {
		if (offset <= size.shownPrefix) return offset;
		if (end ? offset <= size.shownSuffix : offset < size.shownSuffix) {
			return end
				? size.shownPrefix : size.shownPrefix + 1;
		}
		return offset - size.shownSuffix + size.shownPrefix + 1;
	}

	/**
	 * Fixes a placed box's outputs: the size it was given, which the next solve compares (`lastWidth`, `lastHeight`), and
	 * the box it is drawn and hit-tested as, with each edge snapped to the device pixel grid on its own (`snap`) and held
	 * as 32-bit floats, the precision NativeKit's scene records and painting have, so hit testing and painting agree on
	 * every edge. A box that sits between pixels, placed from a pointer, a ratio or a drag, would spread its edges and
	 * borders over two pixels each and look soft. Its edges are snapped from where layout put it (`layoutX`, `layoutY`),
	 * not from its snapped parent, so boxes that meet share the pixel edge they meet at and nothing drifts with depth. A
	 * box with an extent snaps to at least one pixel of it. Its size, text placement and baseline stay as layout computed
	 * them, since a later solve that keeps the box arranges its siblings and parent from them; text and baseline are
	 * published through `outTextX` and the like, relative to the snapped box.
	 */
	function settleOutputs(box:LayoutBox):Void {
		box.lastWidth = box.width;
		box.lastHeight = box.height;
		var left = snap(box.layoutX), top = snap(box.layoutY);
		box.x = single(left);
		box.y = single(top);
		box.outWidth = single(snappedExtent(box.layoutX, box.width, left));
		box.outHeight = single(snappedExtent(box.layoutY, box.height, top));
	}

	/** `value` on the nearest device pixel boundary. */
	inline function snap(value:Float):Float
		return (value * pixelScale).round() / pixelScale;

	/** The extent from the snapped `snappedStart` to the snapped far edge of `start + size`; one pixel when it has some. */
	function snappedExtent(start:Float, size:Float, snappedStart:Float):Float {
		var extent = snap(start + size) - snappedStart;
		return extent == 0.0 && size > 0.0 ? 1.0 / pixelScale : extent;
	}

	internal static inline function single(value:Float):Float
		return runtime.FloatBits.fromInt32(runtime.FloatBits.toInt32(value));

	final placement:LayoutPlacement = LayoutPlacement();
	/** The scroll content being settled, whose descendants `locator` finds; their positions are still relative there. */
	var locatingIn:Null<LayoutBox> = null;
	final locator:LayoutLocator;
	final placedLater:Array<LayoutBox> = [];
	/** The boxes checked every solve whatever changed: sized against an anchor, or carrying content. */
	final rechecked:Array<LayoutBox> = [];
	final target:AnchorRect = AnchorRect();
	final region:AnchorRect = AnchorRect();
	final current:AnchorRect = AnchorRect();

	function placeAnchored(box:LayoutBox, anchor:LayoutAnchor):Void {
		switch anchor.target {
			case Node(id):
				worldBounds(earlier(id, box), target);
			case Area(rect):
				target.set(rect.x, rect.y, rect.width, rect.height);
		}
		region.set(0.0, 0.0, viewportWidth, viewportHeight);
		switch anchor.within {
			case Viewport:
			case Node(id):
				worldBounds(earlier(id, box), region);
			case Area(rect):
				region.set(rect.x, rect.y, rect.width, rect.height);
		}
		worldBounds(box, current);
		var w = current.width, h = current.height, margin = anchor.margin;
		var left = region.x + margin, top = region.y + margin;
		var right = region.x + region.width - margin, bottom = region.y + region.height - margin;
		var vertical = anchor.side == AnchorSide.Below || anchor.side == AnchorSide.Above;
		var x = target.x, y = target.y;
		var side = anchor.side;
		if (side != AnchorSide.Overlap) {
			// The opposite side when the node overflows on its own and the opposite has more room.
			var here = room(side, anchor.gap, left, top, right, bottom);
			if (anchor.flip && here < (vertical ? h : w)
				&& room(opposite(side), anchor.gap, left, top, right, bottom) > here) {
				side = opposite(side);
			}
		}
		// Sized from the anchor: at least as wide across its side as the anchor, at most as long as the room along it.
		var sizedWidth = w, sizedHeight = h;
		if (anchor.matchAnchor) {
			if (vertical || side == AnchorSide.Overlap) sizedWidth = w.max(target.width).min(right - left);
			else sizedHeight = h.max(target.height).min(bottom - top);
		}
		if (anchor.limitToRoom && side != AnchorSide.Overlap) {
			var space = room(side, anchor.gap, left, top, right, bottom).max(0.0);
			if (vertical) sizedHeight = sizedHeight.min(space);
			else sizedWidth = sizedWidth.min(space);
		}
		if (sizedWidth != w || sizedHeight != h) {
			layOut(box, (box.width + sizedWidth - w).max(0.0), (box.height + sizedHeight - h).max(0.0),
				false);
			settleOutputs(box);
			box.composeLocal();
			box.worldEpoch = -1;
			worldBounds(box, current);
			w = current.width;
			h = current.height;
		}
		if (side != AnchorSide.Overlap) {
			var along = switch side {
				case AnchorSide.Below: target.y + target.height + anchor.gap;
				case AnchorSide.Above: target.y - anchor.gap - h;
				case AnchorSide.After: target.x + target.width + anchor.gap;
				case AnchorSide.Before: target.x - anchor.gap - w;
				default: 0.0;
			}
			var across = vertical ? crossStart(target.x, target.width, w, anchor.align,
				anchor.boxAlign) : crossStart(target.y, target.height, h, anchor.align, anchor.boxAlign);
			var size = vertical ? w : h, limit = vertical ? right : bottom, floor = vertical ? left : top;
			if (anchor.flipCross && across + size > limit) {
				var swapped = vertical ? crossStart(target.x, target.width, w, 1.0 - anchor.align,
					1.0 - anchor.boxAlign) : crossStart(target.y, target.height, h, 1.0 - anchor.align,
					1.0 - anchor.boxAlign);
				if (swapped >= floor) across = swapped;
			}
			x = vertical ? across : along;
			y = vertical ? along : across;
		}
		x += box.node.storedStyle.positionX;
		y += box.node.storedStyle.positionY;
		// Kept inside the region; one larger than it keeps its start edge inside. A node that does not flip stays on its
		// side, so the region holds it on the cross axis only.
		if (anchor.side == AnchorSide.Overlap || vertical || anchor.flip) x = left.max(x.min(right - w));
		if (anchor.side == AnchorSide.Overlap || !vertical || anchor.flip) y = top.max(y.min(bottom - h));
		var dx = x - current.x, dy = y - current.y;
		var parent = box.parentBox;
		if (parent != null) {
			// The shift is in viewport space; the node moves in its parent's layout space.
			var determinant = parent.wa * parent.wd - parent.wb * parent.wc;
			if (determinant.abs() < 0.000001)
				throw Exception("An anchored node's parent transform is not invertible");
			var layoutX = (parent.wd * dx - parent.wc * dy) / determinant;
			var layoutY = (parent.wa * dy - parent.wb * dx) / determinant;
			dx = layoutX;
			dy = layoutY;
		}
		if (dx == 0.0 && dy == 0.0) return;
		// Its descendants are placed after it, from its new position: the shift is from where it is drawn.
		box.layoutX = box.x + dx;
		box.layoutY = box.y + dy;
		settleOutputs(box);
		box.composeLocal();
		box.worldEpoch = -1;
	}

	/** The box of the node with `id`, which an anchor names and which must come before `anchored` in tree order. */
	function earlier(id:Int, anchored:LayoutBox):LayoutBox {
		var box = ownsNodes ? laidOutBox(id) : referenceBox(id);
		if (box == null || box == anchored || !before(box, anchored))
			throw Exception("A layout anchor must name a node before the anchored node");
		return box;
	}

	/** A box of this solve by its node's ID, for a solver that keeps its boxes by ID. */
	function referenceBox(id:Int):Null<LayoutBox> {
		var at = retainedById.get(id);
		return at < 0 ? null : retainedBoxes[at];
	}

	/**
	 * Whether `a` comes before `b` in tree order: an ancestor before what it holds, else by the order of the two children of
	 * their nearest common ancestor that hold them; boxes of different trees in neither order. It walks parents and makes
	 * nothing, as a sort calls it for every comparison.
	 */
	internal static function before(a:LayoutBox, b:LayoutBox):Bool {
		var depthA = depthOf(a), depthB = depthOf(b);
		var x:LayoutBox = a, y:LayoutBox = b;
		for (_ in depthB...depthA)
			x = parentOf(x);
		for (_ in depthA...depthB)
			y = parentOf(y);
		if (x == y)
			return depthA < depthB;
		var parentX = x.parentBox, parentY = y.parentBox;
		while (parentX != parentY && parentX != null && parentY != null) {
			x = parentX;
			y = parentY;
			parentX = x.parentBox;
			parentY = y.parentBox;
		}
		return parentX != null && parentX == parentY && parentX.children.indexOf(x) < parentX.children.indexOf(y);
	}

	/** How many ancestors `box` has. */
	static function depthOf(box:LayoutBox):Int {
		var depth = 0, at = box.parentBox;
		while (at != null) {
			depth++;
			at = at.parentBox;
		}
		return depth;
	}

	/** `box`'s parent, which a box `depthOf` counted ancestors for has. */
	static inline function parentOf(box:LayoutBox):LayoutBox {
		var parent = box.parentBox;
		if (parent == null)
			throw Exception("A box has fewer ancestors than its depth");
		return parent;
	}

	function room(side:AnchorSide, gap:Float, left:Float, top:Float, right:Float, bottom:Float):Float {
		return switch side {
			case AnchorSide.Below: bottom - (target.y + target.height + gap);
			case AnchorSide.Above: (target.y - gap) - top;
			case AnchorSide.After: right - (target.x + target.width + gap);
			case AnchorSide.Before: (target.x - gap) - left;
			default: 0.0;
		}
	}

	static function opposite(side:AnchorSide):AnchorSide {
		return switch side {
			case AnchorSide.Below: AnchorSide.Above;
			case AnchorSide.Above: AnchorSide.Below;
			case AnchorSide.After: AnchorSide.Before;
			case AnchorSide.Before: AnchorSide.After;
			default: side;
		}
	}

	static inline function crossStart(start:Float, extent:Float, size:Float, align:Float, boxAlign:Float):Float {
		return start + extent * align - size * boxAlign;
	}

	/** The axis-aligned bounds, in viewport coordinates, of box `index` under its world transform. */
	function worldBounds(box:LayoutBox, out:AnchorRect):Void {
		ensureWorld(box);
		var x0 = box.x, y0 = box.y, x1 = box.x + box.outWidth, y1 = box.y + box.outHeight;
		var ax = box.wa * x0 + box.wc * y0 + box.wtx, ay = box.wb * x0 + box.wd * y0 + box.wty;
		var bx = box.wa * x1 + box.wc * y0 + box.wtx, by = box.wb * x1 + box.wd * y0 + box.wty;
		var cx = box.wa * x0 + box.wc * y1 + box.wtx, cy = box.wb * x0 + box.wd * y1 + box.wty;
		var ex = box.wa * x1 + box.wc * y1 + box.wtx, ey = box.wb * x1 + box.wd * y1 + box.wty;
		var minX = ax.min(bx).min(cx.min(ex)), maxX = ax.max(bx).max(cx.max(ex));
		var minY = ay.min(by).min(cy.min(ey)), maxY = ay.max(by).max(cy.max(ey));
		out.set(minX, minY, maxX - minX, maxY - minY);
	}

	internal static function alignmentX(self:LayoutSelfAlignment, inherited:LayoutAlignmentX):LayoutAlignmentX {
		return switch self {
			case LayoutSelfAlignment.Start: LayoutAlignmentX.Start;
			case LayoutSelfAlignment.End: LayoutAlignmentX.End;
			case LayoutSelfAlignment.Center: LayoutAlignmentX.Center;
			default: inherited;
		}
	}

	internal static function alignmentY(self:LayoutSelfAlignment, inherited:LayoutAlignmentY):LayoutAlignmentY {
		return switch self {
			case LayoutSelfAlignment.Start: LayoutAlignmentY.Start;
			case LayoutSelfAlignment.End: LayoutAlignmentY.End;
			case LayoutSelfAlignment.Center: LayoutAlignmentY.Center;
			case LayoutSelfAlignment.Baseline: LayoutAlignmentY.Baseline;
			default: inherited;
		}
	}

	internal static inline function alignX(align:LayoutAlignmentX, free:Float):Float {
		return align == LayoutAlignmentX.Center ? free * 0.5 : align == LayoutAlignmentX.End ? free : 0.0;
	}

	internal static inline function alignY(align:LayoutAlignmentY, free:Float):Float {
		return align == LayoutAlignmentY.Center ? free * 0.5 : align == LayoutAlignmentY.End ? free : 0.0;
	}

	/** Where `count` children start and the extra gap between them, sharing `free` space by `distribution`. */
	function distribute(distribution:LayoutDistribution, count:Int, free:Float):Spread {
		spread.leading = 0.0;
		spread.gap = 0.0;
		if (count <= 0 || free <= 0.0) return spread;
		switch distribution {
			case LayoutDistribution.Center:
				spread.leading = free * 0.5;
			case LayoutDistribution.End:
				spread.leading = free;
			case LayoutDistribution.SpaceBetween:
				if (count > 1) spread.gap = free / (count - 1);
			case LayoutDistribution.SpaceAround:
				spread.leading = free / (count * 2.0);
				spread.gap = free / count;
			case LayoutDistribution.SpaceEvenly:
				spread.leading = spread.gap = free / (count + 1.0);
			default:
		}
		return spread;
	}

	static inline function clamp(value:Float, minimum:Float, maximum:Float):Float {
		var result = value < minimum ? minimum : value;
		return maximum > 0.0 && result > maximum ? maximum : result;
	}
}

/** A stacking context's lists, held by the box that owns it. */
internal class StackingContext {
	/** The boxes it paints, in tree order: its owner and those below it in no other context. */
	public final members:Array<LayoutBox> = [];
	/** Members unstacked since the last compaction. */
	public var removals = 0;
	/** The contexts nested in it, floating and overlaid, as ranked in paint order. */
	public final floatingChildren:Array<LayoutBox> = [];
	public final overlayChildren:Array<LayoutBox> = [];

	public function new() {}

	public function clear():Void {
		members.truncate(0);
		floatingChildren.truncate(0);
		overlayChildren.truncate(0);
	}
}

/** A node's layout state: what the solver computed for it, and what it keeps of earlier solves. */
internal class LayoutBox {
	public static final NoChildren:Array<LayoutBox> = [];
	// Only a detached box on its solver's free list has no node.
	var boundNode:Null<RenderNode>;
	public var node:RenderNode {
		inline get {
			var current = boundNode;
			if (current == null) throw Exception("Layout box has no owner");
			return current;
		}
		inline set(value) {
			boundNode = value;
			return value;
		}
	}
	/**
	 * Its parent's box, and its children's boxes in order as the last solve that visited it found them (with a spare
	 * list the next visit builds into, once it has had children); and the boxes in its subtree, itself included.
	 */
	public var parentBox:Null<LayoutBox> = null;
	public var children:Array<LayoutBox> = NoChildren;
	public var spareChildren:Null<Array<LayoutBox>> = null;
	public var size:Int = 1;
	/**
	 * Whether it is in the tree the last solve laid out; the solve that last attached it under its parent, and the last
	 * that found its subtree changed.
	 */
	public var attached:Bool = false;
	public var attachStamp:Int = 0;
	public var dirtyStamp:Int = 0;
	/** Whether it is on the list of boxes checked every solve. */
	public var rechecked:Bool = false;
	public var flowChildren:Int = 0;
	public var fitWidth:Float = 0.0;
	public var minWidth:Float = 0.0;
	public var fitHeight:Float = 0.0;
	public var minHeight:Float = 0.0;
	public var width:Float = 0.0;
	public var height:Float = 0.0;
	/** Where its parent arranged it, relative to the parent's origin. */
	public var relX:Float = 0.0;
	public var relY:Float = 0.0;
	/** Where layout put it, in layout coordinates: its children are placed from it. */
	public var layoutX:Float = 0.0;
	public var layoutY:Float = 0.0;
	/** Where it is drawn and hit-tested, in layout coordinates: `layoutX` and `layoutY` on the device pixel grid. */
	public var x:Float = 0.0;
	public var y:Float = 0.0;
	/**
	 * Retention: the solve it was last collected in; whether it was ever laid out, and its size then; whether anything in
	 * its subtree changed; whether this solve kept its subtree's widths; and what its inputs
	 * were that the frame comparison does not report (its content's version, its children).
	 */
	public var seen:Int = 0;
	public var laidOut:Bool = false;
	public var lastWidth:Float = 0.0;
	public var lastHeight:Float = 0.0;
	public var widthKept:Bool = false;
	public var contentVersion:Int = 0;
	public var childSignature:Int = 0;
	public var baseline:Float = 0.0;
	public var hasBaseline:Bool = false;
	/** Whether the baseline is its text's or its content's own, not taken from a child. */
	public var ownBaseline:Bool = false;
	/** For a wrapping parent's child, the line it is on; for a wrapping box, its number of lines. */
	public var line:Int = 0;
	public var lines:Int = 0;
	/** For a growing child, whether this solve held it at its minimum because its share left it smaller. */
	public var growHeld:Bool = false;
	/** For a grid container, its placement and tracks (ADR 0049). */
	public var grid:Null<GridLayout> = null;
	public var text:Null<TextSize> = null;
	/** Kept across solves: the text measured, the content measurements, and the item and geometry last resolved. */
	public var textSize:Null<TextSize> = null;
	public var contentMeasures:Null<ContentMeasures> = null;
	public var item:Null<ResolvedLayoutItem> = null;
	/** The world epoch its world geometry and its item were composed at. */
	public var worldEpoch:Int = -1;
	public var visibleEpoch:Int = -1;
	public var itemEpoch:Int = -1;
	public var solver:Null<LayoutSolver> = null;
	/** The solve whose placement must reach it, and the last that arranged its children. */
	public var visitStamp:Int = 0;
	public var arrangedStamp:Int = 0;
	/** Whether it is on the list of boxes placed every solve. */
	public var special:Bool = false;
	public var placed:Null<PlacedGeometry> = null;
	/** The solve that found something changed at or below this node. */
	public var changeStamp:Int = 0;
	/** Where the text goes, relative to the box, and its width and height there. */
	public var textX:Float = 0.0;
	public var textY:Float = 0.0;
	public var textWidth:Float = 0.0;
	public var textHeight:Float = 0.0;
	/**
	 * Its size, text placement and baseline as published and painted: at 32 bits, as NativeKit's scene records hold them;
	 * its size from edges on the device pixel grid (`LayoutSolver.settleOutputs`).
	 */
	public var outWidth:Float = 0.0;
	public var outHeight:Float = 0.0;
	public var outTextX:Float {
		inline get return LayoutSolver.single(textX);
	}
	public var outTextY:Float {
		inline get return LayoutSolver.single(textY);
	}
	public var outBaseline:Float {
		inline get return LayoutSolver.single(baseline);
	}

	public var measured:Bool = false;
	public var measuredWidth:Float = 0.0;
	public var measuredHeight:Float = 0.0;
	public var contentBaseline:Float = 0.0;
	public var contentHasBaseline:Bool = false;
	/** Whether a placer hid it or an ancestor. */
	public var hidden:Bool = false;
	/**
	 * For a box laid over a range of its parent's text: the range's rectangles, as x, y, width and height each relative
	 * to the text's origin, which it takes the pointer over; the left and top of their union; and the text layout and
	 * range they were found for.
	 */
	public var rangeRects:Null<Array<Float>> = null;
	public var rangeLeft:Float = 0.0;
	public var rangeTop:Float = 0.0;
	public var rangeOf:Null<TextSize> = null;
	public var rangeRevision:Int = -1;
	public var rangeStart:Int = -1;
	public var rangeEnd:Int = -1;
	/** How far a scroll container's content moves left and up, ahead of its own transform. */
	public var scrollX:Float = 0.0;
	public var scrollY:Float = 0.0;
	/** The world transform: x' = wa x + wc y + wtx, y' = wb x + wd y + wty. */
	public var wa:Float = 1.0;
	public var wb:Float = 0.0;
	public var wc:Float = 0.0;
	public var wd:Float = 1.0;
	public var wtx:Float = 0.0;
	public var wty:Float = 0.0;
	/** Resolution: whether it is drawn, the clip it inherits in viewport coordinates, and the one its children inherit. */
	public var visible:Bool = true;
	public var clipX:Float = 0.0;
	public var clipY:Float = 0.0;
	public var clipWidth:Float = 0.0;
	public var clipHeight:Float = 0.0;
	public var childClipX:Float = 0.0;
	public var childClipY:Float = 0.0;
	public var childClipWidth:Float = 0.0;
	public var childClipHeight:Float = 0.0;
	/**
	 * Its own transform, which takes its space into its parent's (its style transform about its origin, less its scroll
	 * offset); with the parent's world transform it makes its own.
	 */
	public var la:Float = 1.0;
	public var lb:Float = 0.0;
	public var lc:Float = 0.0;
	public var ld:Float = 1.0;
	public var ltx:Float = 0.0;
	public var lty:Float = 0.0;
	/** Hit testing: the area it and its descendants take the pointer in, in its own space, and its paint-order key. */
	public var hitX:Float = 0.0;
	public var hitY:Float = 0.0;
	public var hitWidth:Float = 0.0;
	public var hitHeight:Float = 0.0;
	public var owner:Null<LayoutBox> = null;
	public var overlayOwner:Null<LayoutBox> = null;
	public var ownRank:Int = 0;
	public var layerRank:Int = 0;
	/** Its order among its stacking context's members, a key only compared (`OrderKeys`). */
	public var paintKey:Int = OrderKeys.Unordered;
	/** The stacking context it owns, if it owns one: the root and absolute boxes do. */
	public private(set) var stacking:Null<StackingContext> = null;
	/**
	 * What the node passes on to what it paints below it, when last visited: whether it clips, is visible, floats,
	 * is clipped to its parent, and is an anchor.
	 */
	public var passedOn:Int = 0;
	/** Whether it is in its stacking context's members, at its key. */
	public var stacked:Bool = false;
	/** Its floating children's IDs in order, each with the flow sibling before it, hashed, when last visited. */
	public var floatSignature:Int = 0;
	/**
	 * What hit testing reads of the node, as it was when laid out: a reused frame keeps answering queries while the next
	 * build already edits the nodes.
	 */
	public var id:Int = 0;
	public var hitSelf:Bool = false;
	public var hitChildren:Bool = false;
	public var zIndex:Int = 0;
	public var absolute:Bool = false;
	public var overlay:Bool = false;

	public function new(node:RenderNode) {
		this.node = node;
	}

	/** Forget the old binding. A fresh visit sizes, places and stacks the box before it is read again. */
	@:allow(haxeon.ui.layout.LayoutSolver)
	function recycle():Void {
		boundNode = null;
		parentBox = null;
		owner = null;
		overlayOwner = null;
		item = null;
		text = null;
		textSize = null;
		rangeOf = null;
		rangeRects = null;
		rangeRevision = -1;
		rangeStart = -1;
		rangeEnd = -1;
		rangeLeft = 0.0;
		rangeTop = 0.0;
		contentMeasures = null;
		id = 0;
		childSignature = 0;
		floatSignature = 0;
		contentVersion = 0;
		passedOn = 0;
		paintKey = OrderKeys.Unordered;
		ownRank = 0;
		layerRank = 0;
		worldEpoch = -1;
		visibleEpoch = -1;
		itemEpoch = -1;
		lastWidth = 0.0;
		lastHeight = 0.0;
		width = 0.0;
		height = 0.0;
		fitWidth = 0.0;
		fitHeight = 0.0;
		minWidth = 0.0;
		minHeight = 0.0;
		widthKept = false;
		measured = false;
		hasBaseline = false;
		ownBaseline = false;
		contentHasBaseline = false;
		measuredWidth = 0.0;
		measuredHeight = 0.0;
		contentBaseline = 0.0;
		baseline = 0.0;
		textX = 0.0;
		textY = 0.0;
		textWidth = 0.0;
		textHeight = 0.0;
		line = 0;
		lines = 0;
		grid = null;
		scrollX = 0.0;
		scrollY = 0.0;
		x = 0.0;
		y = 0.0;
		layoutX = 0.0;
		layoutY = 0.0;
		relX = 0.0;
		relY = 0.0;
		outWidth = 0.0;
		outHeight = 0.0;
		hidden = false;
		hitX = 0.0;
		hitY = 0.0;
		hitWidth = 0.0;
		hitHeight = 0.0;
	}

	/** Starts its stacking afresh: an empty context of its own when it `owns` one, else none. */
	public function startStacking(owns:Bool):Void {
		var current = stacking;
		if (!owns) stacking = null;
		else if (current == null) stacking = StackingContext();
		else current.clear();
	}

	/** The stacking context it owns; only for an owner. */
	public function ownStacking():StackingContext {
		var current = stacking;
		if (current == null) throw Exception("Layout box " + id + " owns no stacking context");
		return current;
	}

	public inline function setClip(x:Float, y:Float, width:Float, height:Float):Void {
		clipX = x;
		clipY = y;
		clipWidth = width;
		clipHeight = height;
	}

	/** Narrows its own clip to `bounds` on both axes. */
	public function intersectClip(bounds:AnchorRect):Void {
		var right = (clipX + clipWidth).min(bounds.x + bounds.width);
		clipX = clipX.max(bounds.x);
		clipWidth = (right - clipX).max(0.0);
		var bottom = (clipY + clipHeight).min(bounds.y + bounds.height);
		clipY = clipY.max(bounds.y);
		clipHeight = (bottom - clipY).max(0.0);
	}

	/** Narrows the clip its children inherit to `bounds` on the axes it clips. */
	public function intersectChildClip(bounds:AnchorRect, horizontal:Bool, vertical:Bool):Void {
		if (horizontal) {
			var right = (childClipX + childClipWidth).min(bounds.x + bounds.width);
			childClipX = childClipX.max(bounds.x);
			childClipWidth = (right - childClipX).max(0.0);
		}
		if (vertical) {
			var bottom = (childClipY + childClipHeight).min(bounds.y + bounds.height);
			childClipY = childClipY.max(bounds.y);
			childClipHeight = (bottom - childClipY).max(0.0);
		}
	}

	/** Its own transform, from its style transform about its origin and its scroll offset. */
	public function composeLocal():Void {
		var style = node.storedStyle;
		var transform = style.transform;
		var originX = x + outWidth * style.transformOriginX, originY = y + outHeight * style.transformOriginY;
		la = transform.a;
		lb = transform.b;
		lc = transform.c;
		ld = transform.d;
		ltx = originX + transform.tx - (la * originX + lc * originY) - scrollX;
		lty = originY + transform.ty - (lb * originX + ld * originY) - scrollY;
	}

	/** Its world transform: its own after its parent's. */
	public function composeWorld(parent:Null<LayoutBox>):Void {
		if (parent == null) {
			wa = la;
			wb = lb;
			wc = lc;
			wd = ld;
			wtx = ltx;
			wty = lty;
		} else {
			wa = parent.wa * la + parent.wc * lb;
			wb = parent.wb * la + parent.wd * lb;
			wc = parent.wa * lc + parent.wc * ld;
			wd = parent.wb * lc + parent.wd * ld;
			wtx = parent.wa * ltx + parent.wc * lty + parent.wtx;
			wty = parent.wb * ltx + parent.wd * lty + parent.wty;
		}
	}
}

/**
 * A node's last content measurements: one unconstrained by its parent and one at the width it was given, kept while the
 * same content, or measure callback, at the same version measures it.
 */
private class ContentMeasures {
	var content:Null<LayoutContent> = null;
	var fallback:Null<(Int, LayoutMeasureConstraints) -> Null<LayoutMeasureResult>> = null;
	var version:Int = -1;
	final constraints:Array<LayoutMeasureConstraints> = [];
	final results:Array<LayoutMeasureResult> = [];

	public function new() {}

	public function find(content:Null<LayoutContent>,
			fallback:Null<(Int, LayoutMeasureConstraints) -> Null<LayoutMeasureResult>>,
			version:Int, minWidth:Float, maxWidth:Float, minHeight:Float,
			maxHeight:Float):Null<LayoutMeasureResult> {
		if (content != this.content || fallback != this.fallback || version != this.version) return null;
		for (index in 0...this.constraints.length) {
			var kept = this.constraints[index];
			if (kept.minWidth == minWidth && kept.maxWidth == maxWidth
				&& kept.minHeight == minHeight && kept.maxHeight == maxHeight) {
				return results[index];
			}
		}
		return null;
	}

	public function keep(content:Null<LayoutContent>,
			fallback:Null<(Int, LayoutMeasureConstraints) -> Null<LayoutMeasureResult>>,
			version:Int, constraints:LayoutMeasureConstraints,
			result:LayoutMeasureResult):Void {
		if (content != this.content || fallback != this.fallback || version != this.version
			|| this.constraints.length >= 2) {
			this.content = content;
			this.fallback = fallback;
			this.version = version;
			this.constraints.truncate(0);
			results.truncate(0);
		}
		this.constraints.push(constraints);
		results.push(result);
	}
}

/** A node's geometry as a node record carries it, to tell when it changes. */
private class PlacedGeometry {
	var x:Float = 0.0;
	var y:Float = 0.0;
	var width:Float = 0.0;
	var height:Float = 0.0;
	var textX:Float = 0.0;
	var textY:Float = 0.0;
	var textWidth:Float = 0.0;
	var baseline:Float = 0.0;
	var hasBaseline:Bool = false;
	var scrollX:Float = 0.0;
	var scrollY:Float = 0.0;
	var hidden:Bool = false;

	public function new() {}

	public function matches(box:LayoutBox):Bool {
		return x == box.x && y == box.y && width == box.outWidth && height == box.outHeight && textX == box.outTextX
			&& textY == box.outTextY && textWidth == box.textWidth && hasBaseline == box.ownBaseline
			&& (!hasBaseline || baseline == box.outBaseline) && scrollX == box.scrollX && scrollY == box.scrollY
			&& hidden == box.hidden;
	}

	public function take(box:LayoutBox):Void {
		x = box.x;
		y = box.y;
		width = box.outWidth;
		height = box.outHeight;
		textX = box.outTextX;
		textY = box.outTextY;
		textWidth = box.textWidth;
		hasBaseline = box.ownBaseline;
		baseline = box.outBaseline;
		scrollX = box.scrollX;
		scrollY = box.scrollY;
		hidden = box.hidden;
	}
}

/** A node's text measurements, kept while its text and styles stay the same. */
private class TextSize {
	public var text:Null<String> = null;
	public var fontSize:Float = -1.0;
	public var font:Null<FontFamily> = null;
	public var letterSpacing:Float = 0.0;
	public var fontWeight:Int = 0;
	public var fontStyle:Null<FontStyle> = null;
	public var lineHeight:Null<Float> = null;
	public var wrap:Null<TextWrap> = null;
	public var alignment:Null<TextAlignment> = null;
	public var direction:Null<TextDirection> = null;
	public var tabWidth:Int = 0;
	public var truncation:TextTruncation = TextTruncation.None;
	/** What it shapes with: the node's runs, whose paint may since have changed. */
	public var runs:Null<TextRuns> = null;
	/** The cut text layout shows at the width it was last laid out at, or null for all of it, and its runs. */
	public var shown:Null<String> = null;
	public var shownRuns:Null<TextRuns> = null;
	/** Where the shown text cuts the text: its first characters, where its end starts, and how many it has. */
	public var shownPrefix:Int = 0;
	public var shownSuffix:Int = 0;
	public var shownTotal:Int = 0;
	public var measured:Bool = false;
	public var unwrappedWidth:Float = 0.0;
	public var unwrappedHeight:Float = 0.0;
	public var unwrappedBaseline:Float = 0.0;
	public var unwrappedHasBaseline:Bool = false;
	/** The width it was last laid out at, and its height and baseline there. */
	public var laidOutAt:Float = -1.0;
	/** Moves each time it is laid out again, so what was found from an earlier layout is known to be stale. */
	public var revision:Int = 0;
	public var height:Float = 0.0;
	public var baseline:Float = 0.0;
	public var hasBaseline:Bool = false;

	public function new() {}

	public function reset():Void {
		text = null;
		fontSize = -1.0;
		font = null;
		letterSpacing = 0.0;
		fontWeight = 0;
		fontStyle = null;
		lineHeight = null;
		wrap = null;
		alignment = null;
		direction = null;
		tabWidth = 0;
		truncation = TextTruncation.None;
		runs = null;
		shown = null;
		shownRuns = null;
		shownPrefix = 0;
		shownSuffix = 0;
		shownTotal = 0;
		measured = false;
		unwrappedWidth = 0.0;
		unwrappedHeight = 0.0;
		unwrappedBaseline = 0.0;
		unwrappedHasBaseline = false;
		laidOutAt = -1.0;
		revision = 0;
		height = 0.0;
		baseline = 0.0;
		hasBaseline = false;
	}
}

/** Session-scoped unwrapped measurement cache entry for a single text string and style signature. */
private class UnwrappedMeasure {

	public function new(public final fontSize:Float, public final letterSpacing:Float, public final fontWeight:Int,
			public final fontStyle:Null<FontStyle>,
			public final lineHeight:Null<Float>, public final font:Null<FontFamily>,
			public final direction:Null<TextDirection>, public final tabWidth:Int, public final runs:Null<TextRuns>,
			public final width:Float,
			public final height:Float, public final baseline:Float,
			public final hasBaseline:Bool, public final next:Null<UnwrappedMeasure>) {}
}

private class AnchorRect {
	public var x:Float = 0.0;
	public var y:Float = 0.0;
	public var width:Float = 0.0;
	public var height:Float = 0.0;

	public function new() {}

	public inline function set(x:Float, y:Float, width:Float, height:Float):Void {
		this.x = x;
		this.y = y;
		this.width = width;
		this.height = height;
	}
}

private class Spread {
	public var leading:Float = 0.0;
	public var gap:Float = 0.0;

	public function new() {}
}

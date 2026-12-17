package haxeon.ui.core;

import nativekit.ffi.NativeKitUI;
import haxeon.ui.style.StyleState;
import std.reactive.ReactiveRuntime;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.Color;
import haxeon.ui.Paint;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;
import nativekit.ffi.NativeKitTypes.WindowDecorationRegionKind;
import haxeon.ui.LayoutAnchor;
import haxeon.ui.LayoutContent;
import haxeon.ui.LayoutPlacer;
import haxeon.ui.LayoutScroll;
import haxeon.ui.LayoutStyle;
import haxeon.ui.NodeStyle;
import haxeon.ui.Canvas;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.Point;
import haxeon.ui.Rect;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.semantics.Semantics;
import haxeon.platform.PlatformClock;
import haxeon.ui.core.Key;
import haxeon.ui.core.TreeDiff;
import haxeon.ui.core.UiEvent;

/** One Haxe-owned node joins visual layout, interaction, focus, and state identity. */
class RenderNode {
	static inline final FLAG_MAY_CONTAIN_SCOPE:Int = 1 << 0;
	static inline final FLAG_HIT_SELF:Int = 1 << 1;
	static inline final FLAG_HIT_CHILDREN:Int = 1 << 2;
	static inline final FLAG_RESOLVED_PINNED:Int = 1 << 3;
	static inline final FLAG_FOCUSABLE:Int = 1 << 4;
	static inline final FLAG_FOCUS_TRAP:Int = 1 << 5;
	static inline final FLAG_ENABLED:Int = 1 << 6;
	static inline final FLAG_RECORDS_INTERACTION:Int = 1 << 7;
	static inline final FLAG_PAINT_KEY_RESOLVED:Int = 1 << 8;
	static inline final FLAG_CONTROL_PART:Int = 1 << 9;

	var nodeFlags:Int = FLAG_HIT_SELF | FLAG_HIT_CHILDREN | FLAG_ENABLED;

	inline function flag(bit:Int):Bool return (nodeFlags & bit) != 0;
	inline function setFlag(bit:Int, value:Bool):Bool {
		if (value) nodeFlags |= bit;
		else nodeFlags &= ~bit;
		return value;
	}

	// Conservative subtree hint. Detaching a scope can leave an extra branch to visit,
	// but attaching one must mark every ancestor, even on an already mounted tree.
	internal var mayContainScope(get, set):Bool;
	inline function get_mayContainScope():Bool return flag(FLAG_MAY_CONTAIN_SCOPE);
	inline function set_mayContainScope(value:Bool):Bool return setFlag(FLAG_MAY_CONTAIN_SCOPE, value);

	function includeScopesOf(child:RenderNode):Void {
		if (!child.mayContainScope) return;
		var node:Null<RenderNode> = this;
		while (node != null && !node.mayContainScope) {
			node.mayContainScope = true;
			node = node.parent;
		}
	}

	/** Ordinary nodes carry no owner field; only component body roots override this method. */
	internal function scopeOwner():Null<RenderScope> return null;
	/** A retained body root can acquire a new logical owner without allocating a replacement node. */
	internal function setScopeOwner(owner:RenderScope):Void throw new Exception("Only a reserved component root can own a render scope");

	/** The widget this node renders, which events and focus name it by. */
	public final id:WidgetId;

	/** The node's numeric ID (`id.value`), unique within its tree: positive. */
	public final nodeId:Int;

	/** What the node draws: a box, text, an image or custom content. */
	public var visualKind(default, set):LayoutVisualKind = LayoutVisualKind.Box;

	/** Its layout and box style, resolved. */
	public var style(get, set):NodeStyle;
	/**
	 * Behind a getter, so writing a field in place (`node.style.width = x`) is a compile error (E1027) instead of a
	 * change the node never hears of: a style changes only as a whole value, through the setter that marks it. The
	 * layout solver reads the stored value in place: a read through the getter copies every field to use one.
	 */
	@:allow(haxeon.ui.layout)
	@:allow(haxeon.ui.LayoutTransaction)
	@:allow(haxeon.ui.core)
	@:allow(haxeon.ui.semantics)
	var storedStyle:NodeStyle;

	/** The text a text node shows. */
	public var text(default, set):String = "";

	/** How a text node's text is cut when it is wider than the width layout gives it: not, at its end, or in its middle. */
	public var truncation(default, set):TextTruncation = TextTruncation.None;

	/** The color of that text. */
	public var textColor(default, set):Color = DefaultTextColor;
	/**
	 * Most nodes never show text, so absent values use shared immutable defaults. Reading these properties allocates
	 * nothing; assigning a complete style stores its value inline in the optional slot.
	 */
	public var textStyle(get, set):TextStyle;

	/** How that text wraps, aligns and spaces its lines. */
	public var paragraphStyle(get, set):ParagraphStyle;
	var ownTextStyles:Null<LayoutTextStyles> = null;
	/** Color is immutable, and the styles below are only ever read: every node without its own starts from these. */
	static final DefaultTextColor:Color = Color.rgba(1.0, 1.0, 1.0, 1.0);
	static final DefaultTextStyle:TextStyle = new TextStyle();
	static final DefaultParagraphStyle:ParagraphStyle = new ParagraphStyle();
	/** Whether this node's own resolved bounds participate in geometric picking. */
	public var hitSelf(get, set):Bool;
	inline function get_hitSelf():Bool return flag(FLAG_HIT_SELF);
	/** Whether descendants participate in geometric picking below this node. */
	public var hitChildren(get, set):Bool;
	inline function get_hitChildren():Bool return flag(FLAG_HIT_CHILDREN);
	/** Optional external content measured when this node is Custom. */
	public var intrinsicContent(default, set):Null<LayoutContent> = null;
	/** Where the layout places this node, absolutely positioned, after the flow solve; null places it at its position. */
	public var anchor(default, set):Null<LayoutAnchor> = null;
	/** For a scroll container's content, the offset layout moves it by; null for any other node. */
	public var scroll(default, set):Null<LayoutScroll> = null;
	/** For an absolutely positioned node, what places it during layout instead of its position and sizes; or null. */
	public var placer(default, set):Null<LayoutPlacer> = null;
	/** Intrinsic input version. Sampled from an attached provider before submit; otherwise set by its caller. */
	public var measureVersion(default, set):Int = 0;

	/** Shared and empty until the first `add`, so leaves allocate no array; change it only through `add`, `remove` and `replaceWith`. */
	public var children(default, null):Array<RenderNode>;
	static final NoChildren:Array<RenderNode> = [];

	/** The node this one is a child of; null for a root. */
	public var parent(default, null):Null<RenderNode>;

	/**
	 * What changed since the marks were last cleared, which the publish does (ADR 0011, section 6): `InputsChanged` when
	 * one of this node's own inputs was set to another value, `ChildrenChanged` when its children were added, removed or
	 * replaced, and `ChangedBelow` on each ancestor of such a node, so a pass finds every change by descending the
	 * marked subtrees. The solver adds `PlacementChanged` where a solve moved a node or changed its shown text, and
	 * `OrderChanged` where it gave a node another place in paint order without moving it, with `PlacedBelow` on the
	 * ancestors of either; it keeps them apart from the others so its own descent ignores what it placed. Readers of where
	 * nodes are, such as accessibility, take only `PlacementChanged`. `removedChildren` holds the children taken out
	 * meanwhile, which may have moved.
	 */
	public var marks(default, null):Int = 0;

	/** The children taken out of this node since the marks were last cleared, or null for none. */
	@:allow(haxeon.ui.LayoutTransaction)
	var removedChildren(default, null):Null<Array<RenderNode>> = null;

	/** A mark: this node's children were added, removed or replaced. */
	public static inline final ChildrenChanged:Int = 1;

	/** A mark: a node below this one has `ChildrenChanged` or `InputsChanged`. */
	public static inline final ChangedBelow:Int = 2;

	/** A mark: one of this node's own inputs was set to another value. */
	public static inline final InputsChanged:Int = 4;

	/** A mark: a solve moved this node or changed its shown text. */
	public static inline final PlacementChanged:Int = 8;

	/** A mark: a node below this one has `PlacementChanged` or `OrderChanged`. */
	public static inline final PlacedBelow:Int = 16;

	/** A mark: a solve gave this node another place in paint order without moving it. */
	public static inline final OrderChanged:Int = 32;
	/**
	 * The node of this ID that this one was built to replace, until the publish: a rebuilt subtree's nodes are new
	 * objects, and what changed is found by comparing each with the one it replaces (`settleReplacement`). The encoder
	 * finds the children it had, and its removal records, through it.
	 */
	@:allow(haxeon.ui.LayoutTransaction)
	@:allow(haxeon.ui.layout)
	var replaced:Null<RenderNode> = null;

	/** Set by LayoutTransaction to the encode that last visited this node, so duplicates are found without a lookup table. */
	@:allow(haxeon.ui.LayoutTransaction)
	var encodeStamp:Int = 0;
	/** Set by LayoutTransaction when this node's patch record or child list has been queued for the current encode. */
	@:allow(haxeon.ui.LayoutTransaction)
	var recordedStamp:Int = 0;
	@:allow(haxeon.ui.LayoutTransaction)
	var parentStamp:Int = 0;
	/**
	 * The generation of the transaction whose commits NativeKit holds this node's record from, or 0. A transaction's
	 * nodes are those carrying its current generation, one per ID: the record of an ID NativeKit has belongs to that one
	 * object and no other, so the transaction keeps no table of them. A node is published by one session at a time,
	 * as its layout box is laid out by one solver.
	 */
	@:allow(haxeon.ui.LayoutTransaction)
	var submittedGeneration:Int = 0;
	/** The layout state its session's solver keeps for it (ADR 0011, section 6). */
	@:allow(haxeon.ui.layout.LayoutSolver)
	var layoutBox:Null<haxeon.ui.layout.LayoutSolver.LayoutBox> = null;
	var replacedGeometry:Null<ResolvedLayoutItem> = null;

	/** A returning node can reuse its own geometry if its next solve produces the same result. */
	@:allow(haxeon.ui.layout.LayoutSolver)
	function attachBox(box:haxeon.ui.layout.LayoutSolver.LayoutBox):Void {
		layoutBox = box;
		box.item = replacedGeometry;
		replacedGeometry = null;
	}

	/** Detached nodes can outlive a solve. Keep their last observed geometry without retaining the solver. */
	@:allow(haxeon.ui.layout.LayoutSolver)
	function releaseBox():Void {
		var box = layoutBox;
		if (box != null) replacedGeometry = box.item;
		layoutBox = null;
	}

	/**
	 * Where layout placed the node in the last frame, or null before it has been laid out: its geometry,
	 * made when asked (ADR 0011, section 4). Assigning it pins a value instead, as a comparison prior keeps how its node
	 * was, or a test stands in for layout.
	 */
	public var resolved(get, set):Null<ResolvedLayoutItem>;
	var pinnedResolved:Null<ResolvedLayoutItem> = null;
	var resolvedPinned(get, set):Bool;
	inline function get_resolvedPinned():Bool return flag(FLAG_RESOLVED_PINNED);
	inline function set_resolvedPinned(value:Bool):Bool return setFlag(FLAG_RESOLVED_PINNED, value);

	function resolveFromBox():Null<ResolvedLayoutItem> {
		var box = layoutBox;
		if (box == null) return replacedGeometry;
		var solver = box.solver;
		return solver == null ? null : @:privateAccess solver.itemOfBox(box);
	}

	function get_resolved():Null<ResolvedLayoutItem> return resolvedPinned ? pinnedResolved : resolveFromBox();

	/** Whether layout placed the node and draws it. */
	public function isDrawn():Bool {
		if (resolvedPinned) {
			var geometry = pinnedResolved;
			return geometry != null && geometry.visible;
		}
		var box = layoutBox;
		if (box == null) {
			var geometry = replacedGeometry;
			return geometry != null && geometry.visible;
		}
		var solver = box.solver;
		return solver != null && @:privateAccess solver.drawnOfBox(box);
	}

	/** Its bounds in viewport coordinates under its transform, unclipped, read without making its resolved item. */
	public function viewportBounds():Rect {
		if (resolvedPinned) {
			var geometry = pinnedResolved;
			return geometry == null ? new Rect(0.0, 0.0, 0.0, 0.0) : geometry.viewportBounds();
		}
		var box = layoutBox;
		if (box == null) {
			var geometry = replacedGeometry;
			return geometry == null ? new Rect(0.0, 0.0, 0.0, 0.0) : geometry.viewportBounds();
		}
		var solver = box.solver;
		return solver == null ? new Rect(0.0, 0.0, 0.0, 0.0) : @:privateAccess solver.boundsOfBox(box);
	}

	/** Its bounds in viewport coordinates within its clip, as laid out; empty when it is not. */
	public function clippedViewportBounds():Rect {
		if (resolvedPinned) {
			var geometry = pinnedResolved;
			return geometry == null ? new Rect(0.0, 0.0, 0.0, 0.0) : geometry.clippedViewportBounds();
		}
		var box = layoutBox;
		if (box == null) {
			var geometry = replacedGeometry;
			return geometry == null ? new Rect(0.0, 0.0, 0.0, 0.0) : geometry.clippedViewportBounds();
		}
		var solver = box.solver;
		return solver == null ? new Rect(0.0, 0.0, 0.0, 0.0) : @:privateAccess solver.clippedBoundsOfBox(box);
	}

	function set_resolved(value:Null<ResolvedLayoutItem>):Null<ResolvedLayoutItem> {
		resolvedPinned = true;
		pinnedResolved = value;
		return value;
	}

	/** Whether the node currently has resolved layout geometry, checked without materializing `ResolvedLayoutItem`. */
	public function hasResolvedGeometry():Bool {
		if (resolvedPinned)
			return pinnedResolved != null;
		var box = layoutBox;
		if (box == null)
			return replacedGeometry != null;
		return box.solver != null;
	}

	/** Whether the last solve laid it out: it is in that solve's tree. */
	public function isLaidOut():Bool {
		var box = layoutBox;
		return box != null && box.attached;
	}

	/** Whether it comes before `other` in the tree the last solve laid out; both must be laid out. */
	public function precedes(other:RenderNode):Bool {
		var mine = layoutBox, theirs = other.layoutBox;
		return mine != null && theirs != null && mine != theirs
			&& @:privateAccess haxeon.ui.layout.LayoutSolver.before(mine, theirs);
	}

	/**
	 * Takes the place of `previous`, the node of this ID this one was built to replace: its layout state, and its place in
	 * what was submitted, with this node's marks kept until `settleReplacement` narrows them to what differs. When
	 * `previous` replaced another since the publish, this one replaces that one, the node NativeKit has, so rebuilds
	 * between publishes keep no chain.
	 */
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.LayoutTransaction)
	function adopt(previous:RenderNode):Void {
		if (previous == this || replaced != null || previous.nodeId != nodeId) return;
		var original = previous.submittedGeneration == 0 ? previous.replaced : null;
		if (original != null) {
			marks |= previous.marks & (PlacementChanged | OrderChanged);
			replaced = original;
		} else replaced = previous;
		var at = parent;
		while (at != null && at.marks & ChangedBelow == 0) {
			at.marks |= ChangedBelow;
			at = at.parent;
		}
		if (layoutBox == null) {
			var box = previous.layoutBox;
			// The node replaced keeps the geometry it last had, as callbacks may still hold it.
			if (box != null) previous.replacedGeometry = previous.resolveFromBox();
			layoutBox = box;
			previous.layoutBox = null;
		}
	}

	/**
	 * Narrows a replacement's own marks to what differs from the node it replaced, and what that node had marked and not
	 * yet published: each of its own inputs set again by the build that made it, and each child added, marked it
	 * changed. Repeating it changes nothing. The marks it keeps are those below it and its placement.
	 */
	@:allow(haxeon.ui.LayoutTransaction)
	@:allow(haxeon.ui.layout.LayoutSolver)
	function settleReplacement():Void {
		var previous = replaced;
		if (previous == null) return;
		var settled = (marks & (ChangedBelow | PlacementChanged | OrderChanged | PlacedBelow))
			| (previous.marks & (InputsChanged | ChildrenChanged | PlacementChanged | OrderChanged));
		if (!sameInputs(previous)) settled |= InputsChanged;
		if (!sameChildIds(previous)) settled |= ChildrenChanged;
		marks = settled;
	}

	function sameInputs(other:RenderNode):Bool {
		return visualKind == other.visualKind && style == other.style && text == other.text
			&& truncation == other.truncation && textColor == other.textColor
			&& peekTextStyle() == other.peekTextStyle()
			&& peekParagraphStyle() == other.peekParagraphStyle() && hitSelf == other.hitSelf
			&& hitChildren == other.hitChildren && intrinsicContent == other.intrinsicContent && anchor == other.anchor
			&& scroll == other.scroll && placer == other.placer && measureVersion == other.measureVersion
			&& contentRevision == other.contentRevision && geometryRevision == other.geometryRevision
			&& compositeRevision == other.compositeRevision;
	}

	function sameChildIds(other:RenderNode):Bool {
		var mine = children, theirs = other.children;
		if (mine.length != theirs.length) return false;
		for (index in 0...mine.length) {
			var child = mine[index], previous = theirs[index];
			if (child != previous && child.replaced != previous) return false;
		}
		return true;
	}

	/** Marks a node a solve moved or whose shown text it changed, and its ancestors as holding one. */
	@:allow(haxeon.ui.layout.LayoutSolver)
	function markPlacement():Void markPlaced(PlacementChanged);

	/** Marks a node a solve gave another place in paint order, and its ancestors as holding one. */
	@:allow(haxeon.ui.layout.LayoutSolver)
	function markOrder():Void markPlaced(OrderChanged);

	function markPlaced(mark:Int):Void {
		marks |= mark;
		var at = parent;
		while (at != null && at.marks & PlacedBelow == 0) {
			at.marks |= PlacedBelow;
			at = at.parent;
		}
	}

	/** Clears the marks of this node and of the marked subtrees below it, once every pass has read them. */
	public function clearMarks():Void {
		if (marks == 0 && removedChildren == null && replaced == null) return;
		var below = marks & (ChangedBelow | PlacedBelow | ChildrenChanged) != 0;
		marks = 0;
		replaced = null;
		// A node taken out and not put back keeps its marks: what changed in it since it was laid out, which it takes
		// back with it if it returns. One moved elsewhere is cleared there.
		removedChildren = null;
		if (below) for (child in children) child.clearMarks();
	}

	/** Whether the node can take keyboard focus. */
	public var focusable(get, set):Bool;
	inline function get_focusable():Bool return flag(FLAG_FOCUSABLE);
	inline function set_focusable(value:Bool):Bool return setFlag(FLAG_FOCUSABLE, value);

	/** Whether focus stays within the node's subtree, as in a modal dialog: Tab cycles inside it. */
	public var focusTrap(get, set):Bool;
	inline function get_focusTrap():Bool return flag(FLAG_FOCUS_TRAP);
	inline function set_focusTrap(value:Bool):Bool return setFlag(FLAG_FOCUS_TRAP, value);

	/** Whether the node's own bounds take pointer input; computed view over `hitTestBehavior`. */
	public var hitTestSelf(get, set):Bool;

	/** Whether the node, its children, both or neither take pointer input. */
	public var hitTestBehavior(default, set):HitTestBehavior = HitTestBehavior.Auto;
	/** Controls GPU raster reuse for this node's custom paint. */
	public var cachePolicy:CachePolicy;
	/** Set by TreeDiffFrame.mark to the active mark stamp so touched-path checks avoid hash lookups. */
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var diffMarkedStamp:Int = 0;
	/** Committed tree topology recorded by TreeDiffFrame, avoiding a separate topology hash table. */
	static final NoChildIds:Array<Int> = [];
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var topologyStamp:Int = 0;
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var topologyParentId:Int = 0;
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var topologyChildren:Array<Int> = NoChildIds;

	/** Whether the node takes input; a disabled node is skipped by focus and its styles select `Disabled`. */
	public var enabled(get, set):Bool;
	inline function get_enabled():Bool return flag(FLAG_ENABLED);
	inline function set_enabled(value:Bool):Bool return setFlag(FLAG_ENABLED, value);
	/** Generic pseudo-state flags maintained by the routed interaction system. */
	/** Interaction state (hover, press, focus) the widget saw when it built this node. */
	public var states(default, set):StyleState = StyleState.empty();
	/**
	 * Whether a widget recorded interaction state on this node: only then does its paint key take its hover, which custom
	 * paint reads as it paints.
	 */
	public var recordsInteraction(get, never):Bool;
	inline function get_recordsInteraction():Bool return flag(FLAG_RECORDS_INTERACTION);
	inline function setRecordsInteraction(value:Bool):Void setFlag(FLAG_RECORDS_INTERACTION, value);

	/** Invalidate a retained custom display list without changing geometry or text. */
	public function invalidatePaint():Void {
		paintKeyResolved = false;
		paintRevision++;
		invalidationFlags = UiDirtyFlag.NeedsPaint;
	}

	inline function set_states(value:StyleState):StyleState {
		if (states != value || !recordsInteraction) paintKeyResolved = false;
		setRecordsInteraction(true);
		return states = value;
	}

	/**
	 * Keeps the routed state on the node without claiming that a widget built from it: that is what `recordsInteraction`
	 * says. Its parts (`isControlPart`) take the same routed states.
	 */
	@:allow(haxeon.ui.core.EventDispatcher) function routeStates(value:StyleState):Void {
		var recorded = recordsInteraction;
		states = value;
		setRecordsInteraction(recorded);
		var routed = value & InteractionStateStore.Routed;
		for (child in children) if (child.isControlPart) {
			var next = child.states.remove(InteractionStateStore.Routed) | routed;
			if (next != child.states) child.routeStates(next);
		}
	}

	/**
	 * Whether the node is a part of a control, such as a check box's indicator, and takes the routed states of its
	 * parent, the control or another of its parts.
	 */
	public var isControlPart(get, never):Bool;
	inline function get_isControlPart():Bool return flag(FLAG_CONTROL_PART);
	@:allow(haxeon.ui.core.BuildContext) inline function markControlPart():Void setFlag(FLAG_CONTROL_PART, true);

	/** The widget type its style rules select on, such as "button"; set with `setStyleIdentity`. */
	public var styleType:Null<String>;

	/** The widget's key, which a style rule can select on. */
	public var styleKey:Null<String>;

	/** The widget's style id, which a style rule can select on with `#id`. */
	public var styleId:Null<String>;

	/** The style classes it carries, which rules select on with `.class`. */
	public var styleClasses:Array<String>;

	/** Optional command scope contributed by this node and its focused subtree. */
	public var commandScope:Null<String>;
	/** Focused input widgets may route selected commands before consuming their keys.
	 * The predicate receives the winning command ID, after scope and binding resolution.
	 * Other keys still reach the widget; modal focus traps suppress this routing.
	 */
	public var commandShortcutFilter:Null<String->Bool> = null;

	/** The style resolved for the node in this build, or null for an unstyled node. */
	public var computedStyle:Null<ComputedStyle>;

	/**
	 * Its place in the Tab order: 0 follows the tree order, a positive value comes first, in increasing order, and a
	 * negative one is left out.
	 */
	public var tabIndex:Int;
	/** Cursor intent used while this node is hovered or holds pointer capture. */
	public var cursor:Null<CursorShape>;
	/** Native hit-test behavior assigned to this node's resolved bounds. */
	public var windowDecoration:Null<WindowDecorationRegionKind>;
	/** Optional native cursor override for this node's window-chrome region. */
	public var windowDecorationCursor:Null<CursorShape>;

	/** What assistive technology is told about the node; null for a node with nothing to say. */
	public var semantics:Null<Semantics>;
	/** Revision of paint/text content consumed by retained scene caches. */
	public var contentRevision(default, set):Int = 1;
	/** Display-list invalidation independent of native layout content. */
	public var paintRevision(default, null):Int;
	/** Revision of resolved bounds, transforms, clips, and paint order. */
	public var geometryRevision(default, set):Int = 1;
	/** Revision of opacity/effects and other compositing inputs. */
	public var compositeRevision(default, set):Int = 1;
	/** Categories raised while this node was compared with its prior frame. */
	public var invalidationFlags(default, null):UiDirtyFlag;
	/** Most nodes never take handlers, custom paint or decorations, so these are allocated on first use. */
	var handlers:Null<Array<HandlerEntry>>;
	var outsidePointerDownHandlers:Null<Array<UiEvent->Void>>;
	var resolvedHandlers:Null<Array<ResolvedLayoutItem->Void>>;
	var paintData:Null<RenderNodePaintData> = null;
	var paintKeyResolved(get, set):Bool;
	inline function get_paintKeyResolved():Bool return flag(FLAG_PAINT_KEY_RESOLVED);
	inline function set_paintKeyResolved(value:Bool):Bool return setFlag(FLAG_PAINT_KEY_RESOLVED, value);

	inline function ensurePaintData():RenderNodePaintData {
		var existing = paintData;
		if (existing != null) return existing;
		var created = new RenderNodePaintData();
		paintData = created;
		return created;
	}

	@:allow(haxeon.ui.core.ScopeRootBoundary)
	inline function paintHandlerCount():Int
		return paintData == null || paintData.handlers == null ? 0 : paintData.handlers.length;

	@:allow(haxeon.ui.core.ScopeRootBoundary)
	inline function decorationCount():Int
		return paintData == null || paintData.decorations == null ? 0 : paintData.decorations.length;
	/** Shared by every node without classes; never mutated. */
	static final NoStrings:Array<String> = [];

	/** A node for the widget `id`, drawn as `kind`, with `style` or the default layout style. */
	public function new(id:WidgetId,
			kind:LayoutVisualKind = LayoutVisualKind.Box,
			?style:LayoutStyle,
			?resolved:NodeStyle) {
		if (id == null) throw new Exception("Render nodes require a stable widget ID");
		this.id = id;
		this.nodeId = id.value;
		storedStyle = resolved != null ? resolved : (style == null ? new NodeStyle() : NodeStyle.of(style));
		children = NoChildren;
		parent = null;
		cachePolicy = CachePolicy.None;
		styleType = null;
		styleKey = null;
		styleId = null;
		styleClasses = NoStrings;
		commandScope = null;
		computedStyle = null;
		tabIndex = 0;
		cursor = null;
		windowDecoration = null;
		windowDecorationCursor = null;
		semantics = null;
		paintRevision = 1;
		invalidationFlags = UiDirtyFlag.NeedsBuild
			| UiDirtyFlag.NeedsStyle | UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
			| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics
			| UiDirtyFlag.NeedsHitGeometry;
		handlers = null;
		outsidePointerDownHandlers = null;
		resolvedHandlers = null;
		this.visualKind = kind;
		marks = InputsChanged;
	}

	/** Assigns the initial resolved style on a newly constructed node without boxing `NodeStyle` through a nullable parameter. */
	@:allow(haxeon.ui.core.BuildContext)
	inline function setInitialStyle(value:NodeStyle):Void
		storedStyle = value;

	function get_textStyle():TextStyle return peekTextStyle();

	function set_textStyle(value:TextStyle):TextStyle {
		var own = ownTextStyles;
		if (own == null) {
			if (value == DefaultTextStyle) return value;
			ownTextStyles = new LayoutTextStyles(value, DefaultParagraphStyle);
			markInputs();
			return value;
		}
		if (own.text != value) {
			own.text = value;
			markInputs();
		}
		return value;
	}

	function get_paragraphStyle():ParagraphStyle return peekParagraphStyle();

	function set_paragraphStyle(value:ParagraphStyle):ParagraphStyle {
		var own = ownTextStyles;
		if (own == null) {
			if (value == DefaultParagraphStyle) return value;
			ownTextStyles = new LayoutTextStyles(DefaultTextStyle, value);
			markInputs();
			return value;
		}
		if (own.paragraph != value) {
			own.paragraph = value;
			markInputs();
		}
		return value;
	}

	/** Text style value: the node's own, or the shared immutable default. Allocates nothing. */
	public function peekTextStyle():TextStyle {
		var own = ownTextStyles;
		return own == null ? DefaultTextStyle : own.text;
	}

	/** Paragraph style value: the node's own, or the shared immutable default. Allocates nothing. */
	public function peekParagraphStyle():ParagraphStyle {
		var own = ownTextStyles;
		return own == null ? DefaultParagraphStyle : own.paragraph;
	}

	/** Copy immutable typography into a comparison prior without allocating default styles for boxes. */
	public function copyTextStylesTo(target:RenderNode):Void {
		var own = ownTextStyles;
		if (own == null) {
			target.ownTextStyles = null;
		} else {
			var targetOwn = target.ownTextStyles;
			if (targetOwn == null)
				target.ownTextStyles = new LayoutTextStyles(own.text, own.paragraph);
			else {
				targetOwn.text = own.text;
				targetOwn.paragraph = own.paragraph;
			}
		}
	}

	/** A box node. */
	public static function box(id:Int, ?style:LayoutStyle):RenderNode
		return new RenderNode(new WidgetId(id), LayoutVisualKind.Box, style);

	/** A text node showing `value`. */
	public static function textNode(id:Int, value:String, ?style:LayoutStyle):RenderNode {
		var node = new RenderNode(new WidgetId(id), LayoutVisualKind.Text, style);
		node.text = value == null ? "" : value;
		return node;
	}

	/** Creates a Custom node backed by a reusable intrinsic content provider. */
	public static function custom(id:Int, content:LayoutContent, ?style:LayoutStyle):RenderNode {
		if (content == null)
			throw new Exception("Custom layout nodes require intrinsic content");
		var node = new RenderNode(new WidgetId(id), LayoutVisualKind.Custom, style);
		node.intrinsicContent = content;
		return node;
	}

	/** Records what its style rules select on; `BuildContext.styled` does this for a styled node. */
	public function setStyleIdentity(identity:haxeon.ui.style.StyleIdentity):RenderNode {
		styleType = identity.type;
		styleKey = identity.key;
		styleId = identity.id;
		styleClasses = identity.classes;
		return this;
	}

	/**
	 * The build context that made this node, or that the frame comparison adopted it into; told when its children
	 * change, so a frame knows what it touched.
	 */
	@:allow(haxeon.ui.core.BuildContext) @:allow(haxeon.ui.core.TreeDiff) var builtBy:Null<BuildContext> = null;
	@:allow(haxeon.ui.core.BuildContext) var touchedEpoch:Int = -1;
	@:allow(haxeon.ui.core.BuildContext) var editRecordedEpoch:Int = -1;

	inline function childrenChanged():Void {
		var context = builtBy;
		if (context != null) context.touch(this);
	}

	/**
	 * Adds `root`, a node made here or the root a view's build returned, as the node's last child, and returns it. Throws
	 * when it already has a parent or contains this node.
	 */
	public function add(root:ViewRoot):RenderNode {
		var child = root.node();
		if (child == null
			|| child == this
			|| child.parent != null)
			throw new Exception("A render node must have one parent and cannot contain itself");
		var ancestor:Null<RenderNode> = this;
		while (ancestor != null) {
			if (ancestor == child) throw new Exception("Render tree contains a cycle");
			ancestor = ancestor.parent;
		}
		includeScopesOf(child);
		child.parent = this;
		if (children == NoChildren) children = [];
		children.push(child);
		markChildren();
		attached(child);
		childrenChanged();
		return child;
	}

	/** Inserts an unparented child at a stable slot in the render tree. */
	public function insertChild(index:Int, child:RenderNode):RenderNode {
		if (index < 0 || index > children.length) throw new Exception("A child insertion requires a valid slot");
		if (child == null
			|| child == this
			|| child.parent != null)
			throw new Exception("A render node must have one parent and cannot contain itself");
		var ancestor:Null<RenderNode> = this;
		while (ancestor != null) {
			if (ancestor == child) throw new Exception("Render tree contains a cycle");
			ancestor = ancestor.parent;
		}
		if (children == NoChildren) children = [];
		children.insert(index, child);
		includeScopesOf(child);
		child.parent = this;
		markChildren();
		attached(child);
		childrenChanged();
		return child;
	}

	/** Removes `child`. Returns whether it was a child. */
	public function remove(child:RenderNode):Bool {
		if (child == null || children == NoChildren || !children.remove(child)) return false;
		detached(child);
		markChildren();
		childrenChanged();
		return true;
	}

	/** Detaches this node from its current parent so a retained subtree can move. */
	public function detach():RenderNode {
		if (parent == null) return this;
		var previous = parent;
		if (previous.children != NoChildren) previous.children.remove(this);
		previous.detached(this);
		previous.markChildren();
		previous.childrenChanged();
		return this;
	}

	/** A child marked before it was attached (a subtree built before it is added) is found below this node. */
	inline function attached(child:RenderNode):Void {
		if (child.marks != 0 || child.replaced != null) marks |= ChangedBelow;
	}

	function detached(child:RenderNode):Void {
		child.parent = null;
		var removed = removedChildren;
		if (removed == null) {
			removed = [];
			removedChildren = removed;
		}
		removed.push(child);
	}

	function markChildren():Void {
		marks |= ChildrenChanged;
		var at = parent;
		while (at != null && at.marks & ChangedBelow == 0) {
			at.marks |= ChangedBelow;
			at = at.parent;
		}
	}

	/** Marks this node's own inputs changed, and its ancestors as holding a change below. */
	function markInputs():Void {
		marks |= InputsChanged;
		var at = parent;
		while (at != null && at.marks & ChangedBelow == 0) {
			at.marks |= ChangedBelow;
			at = at.parent;
		}
	}

	/** The canonical instance for this identity, after replacement or reconciliation; caches and callbacks follow it. */
	public var replacedBy:Null<RenderNode> = null;

	/** This node's live instance. A callback may capture a build root and resolve it here when it runs. */
	public static function latest(node:RenderNode):RenderNode {
		var current = node;
		var next = current.replacedBy;
		while (next != null) {
			current = next;
			next = current.replacedBy;
		}
		return current;
	}

	/** Puts `next` where this node is in its parent, and detaches this node. */
	public function replaceWith(next:RenderNode):RenderNode {
		var owner = parent;
		if (owner == null) throw new Exception("Only a node with a parent can be replaced in place");
		owner.replaceChild(this, next);
		replacedBy = next;
		return next;
	}

	/** Replaces one child without redirecting references to the removed node. */
	public function replaceChild(previous:RenderNode, next:RenderNode):RenderNode {
		if (previous == null
			|| previous.parent != this) throw new Exception("A replaced child must belong to this render node");
		if (next == null
			|| next == this
			|| next.parent != null) throw new Exception("A replacement render node must be a fresh, unparented node");
		var ancestor:Null<RenderNode> = this;
		while (ancestor != null) {
			if (ancestor == next) throw new Exception("Render tree contains a cycle");
			ancestor = ancestor.parent;
		}
		var index = children.indexOf(previous);
		if (index < 0) throw new Exception("Render tree is inconsistent: node is missing from its parent");
		children[index] = next;
		includeScopesOf(next);
		next.parent = this;
		detached(previous);
		next.adopt(previous);
		markChildren();
		attached(next);
		childrenChanged();
		return next;
	}

	static final fingerprintHash:KeyHash = new KeyHash();

	/**
	 * A hash of what this node shows and how it lays out, from what the frame comparison reads. A debug check compares it
	 * across frames to find changes to the submitted tree that nobody announced (UiContext.verifyRetentionEvery).
	 */
	public function fingerprint():Int {
		return fingerprintText(text, semantics == null ? null : semantics.label);
	}

	/** Inputs before a leaf's explicitly owned live updates; other inputs remain fully checked. */
	public function submittedFingerprint():Int return fingerprint();

	function fingerprintText(text:Null<String>, label:Null<String>):Int {
		var hash = fingerprintHash.reset();
		hash.addInt(haxeon.Diff.fingerprint(style)).addInt(visualKind.rawValue).addString(text)
			.addInt(measureVersion).addBool(hitTestSelf).addBool(focusable).addBool(enabled).addString(label);
		var color = textColor;
		if (color != null) hash.addInt(haxeon.Hashing.hash(color));
		hash.addInt(children.length);
		return hash.a ^ (hash.b * 31);
	}

	/**
	 * A detached copy of what the frame comparison reads from this node (style, layout inputs, hit testing, semantics, revisions,
	 * parent and child order), taken before the node is changed in place so the change is still seen as one.
	 */
	public function snapshotForCompare(?reuse:RenderNode):RenderNode {
		var prior:RenderNode = reuse != null && reuse != this ? reuse : new RenderNode(id, visualKind);
		// Detach `prior` before copying any layout/revision fields so setters' `markInputs()`
		// never walks up a live `parent` and corrupts `ChangedBelow` on the submitted tree.
		prior.parent = null;
		prior.style = storedStyle;
		prior.visualKind = visualKind;
		prior.computedStyle = computedStyle;
		prior.states = states;
		prior.text = text;
		prior.truncation = truncation;
		prior.textColor = textColor;
		prior.measureVersion = measureVersion;
		prior.intrinsicContent = intrinsicContent;
		prior.anchor = anchor;
		prior.scroll = scroll;
		prior.placer = placer;
		copyTextStylesTo(prior);
		if (children.length == 0) {
			if (prior.children != NoChildren) prior.children.truncate(0);
		} else {
			if (prior.children == NoChildren) prior.children = [];
			var kept = prior.children;
			kept.truncate(children.length);
			for (index in 0...children.length)
				if (index < kept.length) kept[index] = children[index];
			else kept.push(children[index]);
		}
		prior.contentRevision = contentRevision;
		prior.paintRevision = paintRevision;
		prior.geometryRevision = geometryRevision;
		prior.compositeRevision = compositeRevision;
		prior.hitTestBehavior = hitTestBehavior;
		prior.semantics = semantics;
		prior.enabled = enabled;
		prior.focusable = focusable;
		prior.focusTrap = focusTrap;
		prior.tabIndex = tabIndex;
		prior.resolvedPinned = false;
		prior.pinnedResolved = null;
		prior.parent = parent;
		return prior;
	}

	/** Converts a point in this node's local space into viewport/global space. */
	public function localToGlobal(point:Point):Point return requireResolved().localToViewport(point);

	/** Converts a viewport/global point into this node's local space. */
	public function globalToLocal(point:Point):Point return requireResolved().viewportToLocal(point);

	/** Converts a point from this node's local space into another node's local space. */
	public function localToNode(point:Point, other:RenderNode):Point {
		if (other == null) throw new Exception("Coordinate conversion requires another render node");
		return other.globalToLocal(localToGlobal(point));
	}

	/** The node's bounds in its own coordinates. Throws before layout. */
	public function localBounds():Rect return requireResolved().localBounds();

	/** The node's bounds in viewport coordinates. Throws before layout. */
	public function globalBounds():Rect {
		if (!hasResolvedGeometry())
			throw new Exception("Render node has no resolved geometry; submit the UI first");
		return viewportBounds();
	}

	/**
	 * Whether `point`, in viewport coordinates, falls on the node, its clipping and shape included. Throws before
	 * layout.
	 */
	public function containsGlobalPoint(point:Point):Bool {
		if (point == null) throw new Exception("Global points cannot be null");
		return requireResolved().hitTest(point.x, point.y);
	}

	/** Sets the typography and color the node's text is laid out and drawn with. */
	@:allow(haxeon.ui.widgets.text.Text) @:allow(haxeon.ui.widgets.text
		.TextField) function applyTextComponents(text:TextStyle,
			paragraph:ParagraphStyle,
			color:Color):RenderNode {
		textColor = color;
		textStyle = text;
		paragraphStyle = paragraph;
		return this;
	}

	/** Capture listeners run before target delivery. Non-bubbling focus events still capture root to target;
	 * a target's default listener runs once, and an ancestor's default listener does not run for them. */
	public function on(kind:UiEventKind, @:escaping handler:UiEvent->Void,
			phase:UiEventPhase = UiEventPhase.Bubble):RenderNode {
		return addHandler(kind, handler, deliveryPhase(phase));
	}

	/** A target-only bubble listener keeps its normal order after target-phase listeners. */
	@:allow(haxeon.ui.widgets.scroll.ScrollView) @:allow(haxeon.ui.widgets.controls
		.Tabs) function onTargetBubble(kind:UiEventKind,
			@:escaping handler:UiEvent->Void):RenderNode {
		return addHandler(kind, handler, TargetBubbleHandler);
	}

	static inline function deliveryPhase(phase:UiEventPhase):HandlerPhase {
		return switch phase {
			case Capture:
				CaptureHandler;
			case Target:
				TargetHandler;
			case Bubble:
				BubbleHandler;
		};
	}

	function addHandler(kind:UiEventKind, @:escaping handler:UiEvent->Void, phase:HandlerPhase,
			primaryClickAlso:Bool = false):RenderNode {
		if (kind == null || handler == null) throw new Exception("Event handlers require a kind and callback");
		if (handlers == null) handlers = [];
		handlers.push(new HandlerEntry(kind, phase, handler, primaryClickAlso));
		return this;
	}

	/** Primary pointer clicks and semantic activation (keyboard/accessibility).
	 * Other mouse buttons remain available to raw Click/context-menu handlers.
	 */
	public function onActivate(@:escaping handler:UiEvent->Void, phase:UiEventPhase = UiEventPhase.Bubble):RenderNode {
		if (handler == null) throw new Exception("Activation handlers require a callback");
		return addHandler(UiEventKind.Activate, handler, deliveryPhase(phase), true);
	}

	/** Runs when a pointer press targets a node outside this node's subtree. */
	public function onPointerDownOutside(@:escaping handler:UiEvent->Void):RenderNode {
		if (handler == null) throw new Exception("Outside pointer handlers require a callback");
		if (outsidePointerDownHandlers == null) outsidePointerDownHandlers = [];
		outsidePointerDownHandlers.push(handler);
		return this;
	}

	@:allow(haxeon.ui.core.RootModifier) function handlerCount():Int return handlers == null ? 0 : handlers.length;

	@:allow(haxeon.ui.core.RootModifier) @:allow(haxeon.ui.core.TreeDiffFrame)
	function resolvedHandlerCount():Int return resolvedHandlers == null ? 0
		: resolvedHandlers.length;

	/** Removes the `count` listeners a modifier added from `start`. */
	@:allow(haxeon.ui.core.AppliedModifier) function removeHandlers(start:Int, count:Int):Void {
		if (count > 0 && handlers != null) handlers.splice(start, count);
	}

	@:allow(haxeon.ui.core.AppliedModifier) function removeResolvedHandlers(start:Int, count:Int):Void {
		if (count > 0 && resolvedHandlers != null) resolvedHandlers.splice(start, count);
	}

	/**
	 * Calls `handler` each time layout places the node, with where it went; for a widget that positions something by
	 * its geometry. Returns the node.
	 */
	public function onResolved(@:escaping handler:ResolvedLayoutItem->Void):RenderNode {
		if (handler == null) throw new Exception("Resolved geometry handlers cannot be null");
		if (resolvedHandlers == null) resolvedHandlers = [];
		resolvedHandlers.push(handler);
		return this;
	}

	/** Assigns this node's bounds to the native window-chrome hit-test map. */
	public function setWindowDecoration(kind:WindowDecorationRegionKind, ?decorationCursor:CursorShape):RenderNode {
		if (kind == null) throw new Exception("Window decoration regions require a kind");
		windowDecoration = kind;
		windowDecorationCursor = decorationCursor;
		if (decorationCursor != null) cursor = decorationCursor;
		if (cursor == null) cursor = cursorForWindowDecoration(kind);
		return this;
	}

	static function cursorForWindowDecoration(kind:WindowDecorationRegionKind):CursorShape {
		return switch kind {
			// A drag region behaves like a native title bar: the platform owns
			// the move cursor during the active drag, not while hovering.
			case WindowDecorationRegionKind.Drag:
				CursorShape.Arrow;
			case WindowDecorationRegionKind.ResizeNorth | WindowDecorationRegionKind.ResizeSouth:
				CursorShape.VerticalResize;
			case WindowDecorationRegionKind.ResizeWest | WindowDecorationRegionKind.ResizeEast:
				CursorShape.HorizontalResize;
			case WindowDecorationRegionKind.ResizeNorthwest | WindowDecorationRegionKind.ResizeSoutheast:
				CursorShape.NwseResize;
			case WindowDecorationRegionKind.ResizeNortheast | WindowDecorationRegionKind.ResizeSouthwest:
				CursorShape.NeswResize;
			case WindowDecorationRegionKind.Client:
				CursorShape.Arrow;
			case _:
				CursorShape.Arrow;
		};
	}

	/**
	 * Adds a custom paint callback. The callback draws in node-local coordinates
	 * with (0, 0) at the node's top-left corner; native layout owns placement,
	 * transforms, and ancestor clipping. A cache key opts the callback into
	 * retained display-list reuse and must change whenever its local output can
	 * change for reasons other than size or computed style.
	 */
	public function onPaint(@:escaping handler:Canvas->ResolvedLayoutItem->Void, ?cacheKey:String):RenderNode {
		if (visualKind != LayoutVisualKind.Custom)
			throw new Exception("Custom paint handlers require a Custom render node");
		if (handler == null) throw new Exception("Render paint handlers cannot be null");
		if (cacheKey != null && cacheKey.isEmpty()) throw new Exception("Render paint cache keys cannot be empty");
		CustomPaintCache.enable();
		var data = ensurePaintData();
		var handlersList = data.handlers;
		var keysList = data.handlerCacheKeys;
		if (handlersList == null || keysList == null) {
			handlersList = [];
			keysList = [];
			data.handlers = handlersList;
			data.handlerCacheKeys = keysList;
		}
		handlersList.push(handler);
		keysList.push(cacheKey);
		paintKeyResolved = false;
		return this;
	}

	/**
	 * Adds a decoration. Supplying a cache key opts it into retained display
	 * list reuse; the key must include any external inputs read by the
	 * decoration that are not represented by computed style or geometry.
	 */
	public function addDecoration(decoration:Decoration, ?cacheKey:String):RenderNode {
		if (visualKind != LayoutVisualKind.Custom)
			throw new Exception("Render decorations require a Custom render node");
		if (decoration == null) throw new Exception("Render decorations cannot be null");
		if (cacheKey != null && cacheKey.isEmpty()) throw new Exception("Render decoration cache keys cannot be empty");
		CustomPaintCache.enable();
		var data = ensurePaintData();
		var decoList = data.decorations;
		var keysList = data.decorationCacheKeys;
		if (decoList == null || keysList == null) {
			decoList = [];
			keysList = [];
			data.decorations = decoList;
			data.decorationCacheKeys = keysList;
		}
		decoList.push(decoration);
		keysList.push(cacheKey);
		paintKeyResolved = false;
		return this;
	}

	@:allow(haxeon.ui.core.UiContext) @:allow(haxeon.ui.core
		.CustomPaintCache) function hasPaintHandler():Bool {
		var data = paintData;
		return (data != null && (data.handlers != null || data.decorations != null)) || hasStyleDecorations();
	}

	/** Normalize styled boxes before comparing or submitting native layout. */
	@:allow(haxeon.ui.core.TreeDiff) function syncPaintKind():Void {
		if (!hasPaintHandler() || visualKind == LayoutVisualKind.Custom) return;
		if (visualKind
			!= LayoutVisualKind.Box)
			throw new Exception("Custom decorations require a Box or Custom render node (" + styleKey + ")");
		visualKind = LayoutVisualKind.Custom;
	}

	inline function get_hitTestSelf():Bool
		return hitTestBehavior == HitTestBehavior.Auto || hitTestBehavior == HitTestBehavior.SelfOnly;

	function set_hitTestSelf(value:Bool):Bool {
		hitTestBehavior = switch hitTestBehavior {
			case HitTestBehavior.Auto | HitTestBehavior.ChildrenOnly:
				value ? HitTestBehavior.Auto : HitTestBehavior.ChildrenOnly;
			case HitTestBehavior.SelfOnly | HitTestBehavior.None:
				value ? HitTestBehavior.SelfOnly : HitTestBehavior.None;
		};
		return value;
	}

	function set_hitTestBehavior(value:HitTestBehavior):HitTestBehavior {
		hitTestBehavior = value;
		applyHitTestPolicy();
		return value;
	}

	function set_visualKind(value:LayoutVisualKind):LayoutVisualKind {
		if (value != visualKind) {
			visualKind = value;
			markInputs();
		}
		return value;
	}

	inline function get_style():NodeStyle return storedStyle;

	function set_style(value:NodeStyle):NodeStyle {
		if (value != storedStyle) {
			storedStyle = value;
			markInputs();
		}
		return value;
	}

	function set_text(value:String):String {
		if (value != text) {
			text = value;
			markInputs();
		}
		return value;
	}

	function set_truncation(value:TextTruncation):TextTruncation {
		if (value != truncation) {
			truncation = value;
			markInputs();
		}
		return value;
	}

	function set_textColor(value:Color):Color {
		if (value != textColor) {
			textColor = value;
			markInputs();
		}
		return value;
	}

	function set_hitSelf(value:Bool):Bool {
		if (value != hitSelf) {
			setFlag(FLAG_HIT_SELF, value);
			markInputs();
		}
		return value;
	}

	function set_hitChildren(value:Bool):Bool {
		if (value != hitChildren) {
			setFlag(FLAG_HIT_CHILDREN, value);
			markInputs();
		}
		return value;
	}

	function set_intrinsicContent(value:Null<LayoutContent>):Null<LayoutContent> {
		if (value != intrinsicContent) {
			intrinsicContent = value;
			markInputs();
		}
		return value;
	}

	function set_anchor(value:Null<LayoutAnchor>):Null<LayoutAnchor> {
		if (value != anchor) {
			anchor = value;
			markInputs();
		}
		return value;
	}

	function set_scroll(value:Null<LayoutScroll>):Null<LayoutScroll> {
		if (value != scroll) {
			scroll = value;
			markInputs();
		}
		return value;
	}

	function set_placer(value:Null<LayoutPlacer>):Null<LayoutPlacer> {
		if (value != placer) {
			placer = value;
			markInputs();
		}
		return value;
	}

	function set_measureVersion(value:Int):Int {
		if (value != measureVersion) {
			measureVersion = value;
			markInputs();
		}
		return value;
	}

	function set_contentRevision(value:Int):Int {
		if (value != contentRevision) {
			contentRevision = value;
			markInputs();
		}
		return value;
	}

	function set_geometryRevision(value:Int):Int {
		if (value != geometryRevision) {
			geometryRevision = value;
			markInputs();
		}
		return value;
	}

	function set_compositeRevision(value:Int):Int {
		if (value != compositeRevision) {
			compositeRevision = value;
			markInputs();
		}
		return value;
	}

	/** The hit policy as the layout node publishes it: whether the node's bounds, and its children, take pointers. */
	function applyHitTestPolicy():Void {
		switch hitTestBehavior {
			case HitTestBehavior.None:
				hitSelf = false;
				hitChildren = false;
			case HitTestBehavior.SelfOnly:
				hitSelf = true;
				hitChildren = false;
			case HitTestBehavior.ChildrenOnly:
				hitSelf = false;
				hitChildren = true;
			case HitTestBehavior.Auto:
				hitSelf = true;
				hitChildren = true;
		}
	}

	/** Returns the complete opt-in fingerprint for safe retained paint reuse. */
	@:allow(haxeon.ui.core.CustomPaintCache) function retainedPaintKey():Null<String> {
		if (paintKeyResolved) return paintData == null ? null : paintData.paintKey;
		paintKeyResolved = true;
		if (paintData != null) paintData.paintKey = null;
		if (!hasPaintHandler()) return null;
		var base = buildBasePaintKey();
		if (base == null) return null;
		var style = computedStyle == null ? null : computedStyle.getDecorationsReadOnly();
		var result = style != null && style.decorations.length > 0 ? base + "|style-decorations:" + style.key() : base;
		// Existing content revisions and routed states invalidate the complete local fingerprint.
		var resolvedKey = recordsInteraction
			? result + "|hover:" + (states & haxeon.ui.style.StyleState.Hovered).rawValue : result;
		ensurePaintData().paintKey = resolvedKey;
		return resolvedKey;
	}

	function buildBasePaintKey():Null<String> {
		var result = "paint";
		var data = paintData;
		if (data != null && data.handlerCacheKeys != null) for (key in data.handlerCacheKeys) {
			if (key == null) return null;
			result += "|handler:" + key;
		}
		if (data != null && data.decorationCacheKeys != null) for (key in data.decorationCacheKeys) {
			if (key == null) return null;
			result += "|decoration:" + key;
		}
		return result;
	}

	/** Fingerprint for local compositor metadata; transforms are native placement. */
	@:allow(haxeon.ui.core.CustomPaintCache) function retainedCompositeKey():Null<String> {
		if (!hasCompositePaint()) return null;
		var style = computedStyle == null ? ComputedStyle.empty() : computedStyle;
		var effects = style.getEffectsReadOnly(StyleProperty.Effects);
		var backdropEffects = style.getEffectsReadOnly(StyleProperty.BackdropEffects);
		var mask = style.getMaskReadOnly();
		var maskKey = mask == null ? "" : mask.describe();
		if (mask != null && mask.image != null) maskKey += ":image=" + mask.image.identity;
		return "opacity:" + style.getNumber(StyleProperty.Opacity) + "|effects:" + (effects == null ? ""
			: effects.key()) + "|backdrop:" + (backdropEffects == null ? "" : backdropEffects.key()) + "|mask:"
			+ maskKey;
	}

	/** Runs after every node in the submitted tree has received this layout pass's geometry. */
	@:allow(haxeon.ui.core.UiContext) function didResolve():Void {
		var item = resolved;
		if (item != null
			&& resolvedHandlers != null) for (handler in resolvedHandlers) ReactiveRuntime.withoutTracking1(handler,
			item);
	}

	@:allow(haxeon.ui.core.CustomPaintCache) function paintContent(canvas:Canvas):Bool {
		var item = resolved;
		if (item == null || !isDrawn() || !hasPaintHandler()) return false;
		var started = RenderCost.time(), encodedBefore = RenderCost.encode;
		var style = computedStyle;
		var styleDecorations = style == null ? null : style.getDecorationsReadOnly();
		if (style != null && styleDecorations != null && nativeShadowDecoration() == null)
			for (decoration in styleDecorations.decorations) decoration.paint(canvas, item, style);
		var data = paintData;
		var decoList = data == null ? null : data.decorations;
		if (decoList != null && decoList.length > 0) {
			var decorationStyle = style == null ? ComputedStyle.empty() : style;
			for (decoration in decoList) decoration.paint(canvas, item, decorationStyle);
		}
		var handlersList = data == null ? null : data.handlers;
		if (handlersList != null) for (handler in handlersList) handler(canvas, item);
		if (RenderCost.enabled) RenderCost.callbacks += PlatformClock.now() - started
			- (RenderCost.encode - encodedBefore);
		return true;
	}

	@:allow(haxeon.ui.core.CustomPaintCache) function hasCompositePaint():Bool {
		var style = computedStyle;
		if (style == null || !isDrawn() || !hasPaintHandler()) return false;
		var opacity = style.getNumber(StyleProperty.Opacity);
		var effects = style.getEffectsReadOnly(StyleProperty.Effects);
		var hasEffects = effects != null && effects.effects.length > 0;
		var backdropEffects = style.getEffectsReadOnly(StyleProperty.BackdropEffects);
		var hasBackdropEffects = backdropEffects != null && backdropEffects.effects.length > 0;
		var mask = style.getMaskReadOnly();
		return opacity < 1.0 || hasEffects || hasBackdropEffects || mask != null;
	}

	/** Emits only the framework-owned layer metadata; it has no draw commands. */
	@:allow(haxeon.ui.core.CustomPaintCache) function paintComposite(canvas:Canvas):Bool {
		var item = resolved;
		if (item == null || !hasCompositePaint()) return false;
		var style = computedStyle == null ? ComputedStyle.empty() : computedStyle;
		var opacity = style.getNumber(StyleProperty.Opacity);
		var effects = style.getEffects(StyleProperty.Effects);
		var hasEffects = effects != null && effects.effects.length > 0;
		var backdropEffects = style.getEffects(StyleProperty.BackdropEffects);
		var hasBackdropEffects = backdropEffects != null && backdropEffects.effects.length > 0;
		var mask = style.getMask();
		canvas.beginLayer(opacity,
			CompositeMode.SourceOver,
			item.localBounds(),
			hasEffects ? effects : null,
			mask,
			hasBackdropEffects ? backdropEffects : null);
		canvas.endLayer();
		return true;
	}

	@:allow(haxeon.ui.core.UiContext) function paint(canvas:Canvas):Bool {
		var item = resolved;
		if (item == null || !hasPaintHandler() || !isDrawn()) return false;
		if (hasCompositePaint()) {
			var content:Canvas->Void = (target:Canvas) -> {
				paintContent(target);
			};
			var style = computedStyle == null ? ComputedStyle.empty() : computedStyle;
			var effects = style.getEffects(StyleProperty.Effects);
			var backdropEffects = style.getEffects(StyleProperty.BackdropEffects);
			var mask = style.getMask();
			canvas.withLayer(style.getNumber(StyleProperty.Opacity),
				content,
				CompositeMode.SourceOver,
				item.bounds(),
				effects != null && effects.effects.length > 0 ? effects : null,
				mask,
				backdropEffects != null && backdropEffects.effects.length > 0 ? backdropEffects : null);
		} else {
			paintContent(canvas);
		}
		return true;
	}

	function hasStyleDecorations():Bool {
		if (computedStyle == null) return false;
		var value = computedStyle.getDecorationsReadOnly();
		return value != null && value.decorations.length > 0 && nativeShadowDecoration() == null;
	}

	/**
	 * When a node's only style decoration is a single `ShadowDecoration`, native layout paints it directly via
	 * `RenderCommandKind::BoxShadow` (avoiding `CustomPaintCache` / `DisplayList`).
	 */
	@:allow(haxeon.ui
		.LayoutTransaction) function nativeShadowDecoration():Null<haxeon.ui.style.Decoration.ShadowDecoration> {
		var style = computedStyle;
		if (style == null) return null;
		var chain = style.getDecorationsReadOnly();
		if (chain == null || chain.decorations.length != 1) return null;
		var first = chain.decorations[0];
		return first.kind == DecorationKind.Shadow ? cast first : null;
	}

	/**
	 * Whether the style's shadow properties draw a shadow of their own: a visible `shadowColor` and no explicit
	 * shadow decoration, which would draw it instead. Painted natively behind the background via `BoxShadow`.
	 */
	@:allow(haxeon.ui.LayoutTransaction) function hasStyleShadow():Bool {
		var style = computedStyle;
		if (style == null || style.getColor(StyleProperty.ShadowColor).alpha <= 0.0) return false;
		var chain = style.getDecorationsReadOnly();
		if (chain != null) for (decoration in chain.decorations) if (decoration.kind == DecorationKind.Shadow)
			return false;
		return true;
	}

	/**
	 * Whether the style's border properties draw a border of their own: a visible `borderWidth` and `borderColor`, and no
	 * explicit border decoration, which would draw it instead. Painted natively over the background and under the children.
	 */
	@:allow(haxeon.ui.LayoutTransaction) function hasStyleBorder():Bool {
		var style = computedStyle;
		if (style == null || style.getNumber(StyleProperty.BorderWidth) <= 0.0
			|| style.getColor(StyleProperty.BorderColor).alpha <= 0.0) return false;
		var chain = style.getDecorationsReadOnly();
		if (chain != null) for (decoration in chain.decorations) if (decoration.kind == DecorationKind.Border)
			return false;
		return true;
	}

	/**
	 * Carries retained-scene revisions across freshly built trees. The view
	 * layer still submits a complete layout transaction, but downstream work
	 * can now distinguish content, geometry, and composition changes.
	 */
	@:allow(haxeon.ui.core.TreeDiff) function syncRevisions(previous:Null<RenderNode>,
			diff:StyleDiff,
			accumulate:Bool):Void {
		var preserved = accumulate ? invalidationFlags : UiDirtyFlag.None;
		if (previous == null) {
			invalidationFlags = UiDirtyFlag.NeedsBuild
				| UiDirtyFlag.NeedsStyle | UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
				| UiDirtyFlag.NeedsPaint
				| UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics | UiDirtyFlag.NeedsHitGeometry;
			return;
		}

		contentRevision = previous.contentRevision;
		paintRevision = previous.paintRevision;
		geometryRevision = previous.geometryRevision;
		compositeRevision = previous.compositeRevision;
		invalidationFlags = UiDirtyFlag.None;
		var contentChanged = false;
		var geometryChanged = false;
		var compositeChanged = false;
		if (diff.changed) {
			invalidationFlags = UiDirtyFlag.NeedsStyle | styleDirtyFlags(diff.impact);
			if (diff.impact.contains(StyleImpact.Paint)
				|| diff.impact.contains(StyleImpact.TextLayout)) contentChanged = true;
			if (diff.impact.contains(StyleImpact.Layout) || diff.impact.contains(StyleImpact.TextLayout)
				|| diff.impact.contains(StyleImpact.HitGeometry)) geometryChanged = true;
			if (diff.impact.contains(StyleImpact.Composite)) compositeChanged = true;
		}

		var rawFlags = layoutInputDiffFlags(previous);
		invalidationFlags |= rawFlags;
		if (rawFlags.contains(UiDirtyFlag.NeedsPaint)
			|| rawFlags.contains(UiDirtyFlag.NeedsTextLayout)) contentChanged = true;
		if (rawFlags.contains(UiDirtyFlag.NeedsLayout) || rawFlags.contains(UiDirtyFlag.NeedsTextLayout)
			|| rawFlags.contains(UiDirtyFlag.NeedsHitGeometry)) geometryChanged = true;
		if (rawFlags.contains(UiDirtyFlag.NeedsComposite)) compositeChanged = true;

		// Text and external intrinsic content are not represented by computed
		// style, so classify them explicitly as both content and geometry.
		if (visualKind != previous.visualKind || text != previous.text
			|| truncation != previous.truncation
			|| measureVersion
			!= previous.measureVersion || intrinsicContent != previous.intrinsicContent) {
			contentChanged = true;
			geometryChanged = true;
			invalidationFlags |= UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint;
		}

		// Placement is a layout input that computed style does not hold either.
		if (anchor != previous.anchor) {
			geometryChanged = true;
			invalidationFlags |= UiDirtyFlag.NeedsLayout;
		}
		if (hitTestBehavior != previous.hitTestBehavior) {
			geometryChanged = true;
			invalidationFlags |= UiDirtyFlag.NeedsHitGeometry;
		}
		if (!Semantics.same(semantics,
			previous.semantics) || enabled != previous.enabled || focusable != previous.focusable || focusTrap
			!= previous.focusTrap || tabIndex != previous.tabIndex) invalidationFlags |= UiDirtyFlag.NeedsSemantics;
		if (contentChanged) {
			paintKeyResolved = false;
			contentRevision++;
			paintRevision++;
		}
		if (geometryChanged) geometryRevision++;
		if (compositeChanged) compositeRevision++;
		invalidationFlags |= preserved;
	}

	/** LayoutStyle fields by what a change to them invalidates; every field is in at least one (styleFieldsClassified). */
	static final StyleLayoutFields:Int = haxeon.Diff.bit(\NodeStyle.width) | haxeon.Diff.bit(\NodeStyle.height)
		| haxeon.Diff.bit(\NodeStyle.aspectRatio) | haxeon.Diff.bit(\NodeStyle.direction)
		| haxeon.Diff.bit(\NodeStyle.childAlignX) | haxeon.Diff.bit(\NodeStyle.childAlignY)
		| haxeon.Diff.bit(\NodeStyle.childDistribution) | haxeon.Diff.bit(\NodeStyle.positioning)
		| haxeon.Diff.bit(\NodeStyle.wrapMode) | haxeon.Diff.bit(\NodeStyle.rowGap)
		| haxeon.Diff.bit(\NodeStyle.columnGap) | haxeon.Diff.bit(\NodeStyle.alignSelf)
		| haxeon.Diff.bit(\NodeStyle.positionX) | haxeon.Diff.bit(\NodeStyle.positionY)
		| haxeon.Diff.bit(\NodeStyle.padding) | haxeon.Diff.bit(\NodeStyle.childGap);
	static final StyleHitFields:Int = haxeon.Diff.bit(\NodeStyle.zIndex) | haxeon.Diff.bit(\NodeStyle.clipToParent)
		| haxeon.Diff.bit(\NodeStyle.overlay) | haxeon.Diff.bit(\NodeStyle.clipHorizontal)
		| haxeon.Diff.bit(\NodeStyle.clipVertical) | haxeon.Diff.bit(\NodeStyle.visible);
	static final StylePaintFields:Int = StyleHitFields | haxeon.Diff.bit(\NodeStyle.background)
		| haxeon.Diff.bit(\NodeStyle.radiusTopLeft) | haxeon.Diff.bit(\NodeStyle.radiusTopRight)
		| haxeon.Diff.bit(\NodeStyle.radiusBottomRight) | haxeon.Diff.bit(\NodeStyle.radiusBottomLeft);
	static final StyleTransformFields:Int = haxeon.Diff.bit(\NodeStyle.transform)
		| haxeon.Diff.bit(\NodeStyle.transformOriginX) | haxeon.Diff.bit(\NodeStyle.transformOriginY);

	/** Whether every NodeStyle field invalidates something when it changes: a new field must join a group above. */
	public static function styleFieldsClassified():Bool return (StyleLayoutFields
		| StylePaintFields | StyleHitFields | StyleTransformFields) == haxeon.Diff.all<NodeStyle>();

	/** Classifies concrete RenderNode mutations that bypass computed styles. */
	function layoutInputDiffFlags(previous:RenderNode):UiDirtyFlag {
		var flags = UiDirtyFlag.empty();
		var beforeStyle = previous.style;
		var afterStyle = style;
		// Generated from LayoutStyle's fields (haxeon.Diff); styleFieldsClassified checks each is in a group below.
		var changed = haxeon.Diff.mask(beforeStyle, afterStyle);
		if ((changed & StyleLayoutFields) != 0) flags |= UiDirtyFlag.NeedsLayout;
		if ((changed & StylePaintFields) != 0 || !haxeon.Equality.equals(previous.textColor,
			textColor)) flags |= UiDirtyFlag.NeedsPaint;
		if ((changed & StyleHitFields) != 0) flags |= UiDirtyFlag.NeedsHitGeometry;
		if ((changed & StyleTransformFields) != 0) flags |= UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsHitGeometry;
		if (!haxeon.Equality.equals(previous.peekTextStyle(), peekTextStyle())
			|| !haxeon.Equality.equals(previous.peekParagraphStyle(),
			peekParagraphStyle())) flags |= UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsPaint
			| UiDirtyFlag.NeedsLayout;
		return flags;
	}

	@:allow(haxeon.ui.core.EventDispatcher) function invoke(event:UiEvent):Void {
		if (event.phase == UiEventPhase.Target) {
			invokePhase(event, UiEventPhase.Target);
			if (!event.immediatePropagationStopped) invokePhase(event, UiEventPhase.Bubble);
		} else invokePhase(event, event.phase);
	}

	/** Whether this node can observe the routed event in its position on the path. */
	@:allow(haxeon.ui.core.EventDispatcher) function hasEventHandler(kind:UiEventKind, target:Bool):Bool {
		var entries = handlers;
		if (entries != null) for (entry in entries) if ((entry.kind == kind
			|| (entry.primaryClickAlso && kind == UiEventKind.Click)) && (target
			? entry.phase != CaptureHandler : (entry.phase == CaptureHandler || entry.phase == BubbleHandler)))
			return true;
		return false;
	}

	@:allow(haxeon.ui.core.EventDispatcher) inline function hasPointerDownOutsideHandlers():Bool
		return outsidePointerDownHandlers != null;

	@:allow(haxeon.ui.core.EventDispatcher) function invokePointerDownOutside(event:UiEvent):Void {
		if (outsidePointerDownHandlers == null) return;
		for (handler in outsidePointerDownHandlers) {
			event.currentTarget = id;
			event.phase = UiEventPhase.Target;
			handler(event);
			if (event.propagationStopped) return;
		}
	}

	function invokePhase(event:UiEvent, phase:UiEventPhase):Void {
		var delivery = deliveryPhase(phase);
		var entries = handlers;
		if (entries == null) return;
		// Handlers registered while one runs are visited too, as when each kind and phase had its own list.
		var index = 0;
		while (index < entries.length) {
			var entry = entries[index++];
			if ((entry.kind != event.kind
				&& !(entry.primaryClickAlso && event.kind == UiEventKind.Click && event.button == 0))
				|| (entry.phase != delivery
				&& !(entry.phase == TargetBubbleHandler && phase == UiEventPhase.Bubble && event.target.equals(id))))
				continue;
			entry.handler(event);
			if (event.immediatePropagationStopped) return;
		}
	}

	/** The node of the widget `id` in this subtree, or null. */
	public function find(id:WidgetId):Null<RenderNode> {
		if (id == null) return null;
		return findFrom(this, id, ++findCounter);
	}

	/** Identifies one find() call, so a node reached twice (a cycle, or two parents) is searched once. */
	static var findCounter:Int = 0;
	var findStamp:Int = 0;

	/** Pre-order search that allocates nothing: each node carries the stamp of the last search that visited it. */
	static function findFrom(node:RenderNode, id:WidgetId, stamp:Int):Null<RenderNode> {
		if (node.findStamp == stamp) return null;
		node.findStamp = stamp;
		if (node.id.equals(id)) return node;
		var children = node.children;
		for (index in 0...children.length) {
			var child = children[index];
			if (child == null) continue;
			var found = findFrom(child, id, stamp);
			if (found != null) return found;
		}
		return null;
	}

	/** Calls `visit` on this node and every descendant, parents before children. */
	public function walk(visit:RenderNode->Void):Void {
		visit(this);
		for (child in children) child.walk(visit);
	}

	function requireResolved():ResolvedLayoutItem {
		if (resolved == null) throw new Exception("Render node has no resolved geometry; submit the UI first");
		return cast resolved;
	}
	static function styleDirtyFlags(impact:StyleImpact):UiDirtyFlag {
		var result = UiDirtyFlag.empty();
		if (impact.contains(StyleImpact.Layout)) result |= UiDirtyFlag.NeedsLayout;
		if (impact.contains(StyleImpact.TextLayout)) result |= UiDirtyFlag.NeedsTextLayout;
		if (impact.contains(StyleImpact.Paint)) result |= UiDirtyFlag.NeedsPaint;
		if (impact.contains(StyleImpact.Composite)) result |= UiDirtyFlag.NeedsComposite;
		if (impact.contains(StyleImpact.Semantics)) result |= UiDirtyFlag.NeedsSemantics;
		if (impact.contains(StyleImpact.HitGeometry)) result |= UiDirtyFlag.NeedsHitGeometry;
		return result;
	}

}

/** Lazily allocated because most layout nodes do not carry text. Its immutable values stay inline in this holder. */
private class LayoutTextStyles {
	public var text:TextStyle;
	public var paragraph:ParagraphStyle;

	public function new(text:TextStyle, paragraph:ParagraphStyle) {
		this.text = text;
		this.paragraph = paragraph;
	}
}

/** One event handler and the kind and phase it listens to; a node has few, so a flat list beats a map per node. */
private class HandlerEntry {
	public final kind:UiEventKind;
	public final phase:HandlerPhase;
	public final handler:UiEvent->Void;
	public final primaryClickAlso:Bool;

	public function new(kind:UiEventKind, phase:HandlerPhase, @:escaping handler:UiEvent->Void,
			primaryClickAlso:Bool = false) {
		this.kind = kind;
		this.phase = phase;
		this.handler = handler;
		this.primaryClickAlso = primaryClickAlso;
	}

}

/** Listener selection is distinct from the phase observed by an event handler. */
private enum HandlerPhase {
	CaptureHandler;
	TargetHandler;
	BubbleHandler;
	TargetBubbleHandler;
}

/** Rendering cache policy for a retained custom-paint plane. */
typedef CachePolicy = NativeKitUI.UiLayoutCachePolicy;

/** Platform-independent cursor intent for a render node. */
typedef CursorShape = nativekit.ffi.NativeKitTypes.NativeCursorShape;

/** Controls whether a render node contributes itself, its descendants, or neither to hit testing. */
enum HitTestBehavior {
	/** Hit-test this node and traverse its children. */
	Auto;
	/** Exclude this node and its entire subtree from hit testing. */
	None;
	/** Hit-test this node but do not traverse its children. */
	SelfOnly;
	/** Traverse children but never hit-test this node's own bounds. */
	ChildrenOnly;
}

/** Work categories used by the style/layout invalidation boundary. */
enum abstract UiDirtyFlag(Int) implements Flags {
	/** No work is pending. */
	var None = 0;

	/** Views must be built again. */
	var NeedsBuild = 1 << 0;

	/** Computed styles must be resolved again. */
	var NeedsStyle = 1 << 1;

	/** Text must be shaped again. */
	var NeedsTextLayout = 1 << 2;

	/** Sizes and positions must be computed again. */
	var NeedsLayout = 1 << 3;

	/** The UI must be drawn again. */
	var NeedsPaint = 1 << 4;

	/** Layers must be composited again. */
	var NeedsComposite = 1 << 5;

	/** What assistive technology is told must be updated. */
	var NeedsSemantics = 1 << 6;
	/** Resolved transforms, clips, bounds, or paint order must be refreshed. */
	var NeedsHitGeometry = 1 << 7;
}

/** Lazily allocated custom-paint and decoration storage, kept off ordinary box/text nodes. */
private class RenderNodePaintData {
	public var handlers:Null<Array<Canvas->ResolvedLayoutItem->Void>> = null;
	public var handlerCacheKeys:Null<Array<Null<String>>> = null;
	public var paintKey:Null<String> = null;
	public var decorations:Null<Array<Decoration>> = null;
	public var decorationCacheKeys:Null<Array<Null<String>>> = null;

	public function new() {}
}

/** Rendering/layout representation, independent from semantic role. */
typedef LayoutVisualKind = NativeKitUI.UiLayoutVisualKind;

/** How layout cuts text wider than its width, with an ellipsis standing for what it leaves out. */
enum TextTruncation {
	/** All of it, overflowing. */
	None;

	/** Its start, then the ellipsis. */
	End;

	/** Its start and its end around the ellipsis. */
	Middle;
}

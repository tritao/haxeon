package haxeon.ui.core;

import nativekit.ffi.NativeKitUI;
import haxeon.ui.style.StyleState;
import std.reactive.ReactiveRuntime;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.Color;
import haxeon.ui.Paint;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;
import haxeon.ui.TextRuns;
import nativekit.ffi.NativeKitWindowTypes.WindowDecorationRegionKind;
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
import haxeon.ui.semantics.Semantics.LiveSemantics;
import haxeon.platform.app.PlatformClock;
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
	static inline final FLAG_POOLABLE:Int = 1 << 7;
	static inline final SHIFT_VISUAL_KIND:Int = 8;
	static inline final MASK_VISUAL_KIND:Int = 3 << SHIFT_VISUAL_KIND;
	static inline final SHIFT_HIT_BEHAVIOR:Int = 10;
	static inline final MASK_HIT_BEHAVIOR:Int = 3 << SHIFT_HIT_BEHAVIOR;

	// Group reference fields together before 32-bit integer fields to avoid 64-bit alignment padding.
	/** Shared immutable holder for this node's resolved `NodeStyle`, keeping `RenderNode` compact. */
	@:allow(haxeon.ui.core)
	var styleBox:NodeStyleBox;
	var textData:Null<RenderNodeTextData> = null;
	var extras:Null<RenderNodeExtras> = null;

	/** Shared and empty until the first `add`, so leaves allocate no array; change it only through `add`, `remove` and `replaceWith`. */
	public private(set) var children:Array<RenderNode>;

	/** The node this one is a child of; null for a root. */
	public private(set) var parent:Null<RenderNode>;

	/** The children taken out of this node since the marks were last cleared, or null for none. */
	@:allow(haxeon.ui.LayoutTransaction)
	private(set) var removedChildren:Null<Array<RenderNode>> = null;

	/**
	 * The node of this ID that this one was built to replace, until the publish: a rebuilt subtree's nodes are new
	 * objects, and what changed is found by comparing each with the one it replaces (`settleReplacement`). The encoder
	 * finds the children it had, and its removal records, through it.
	 */
	@:allow(haxeon.ui.LayoutTransaction)
	@:allow(haxeon.ui.layout)
	var replaced:Null<RenderNode> = null;

	/** The layout state its session's solver keeps for it (ADR 0011, section 6). */
	@:allow(haxeon.ui.layout.LayoutSolver)
	var layoutBox:Null<haxeon.ui.layout.LayoutSolver.LayoutBox> = null;
	var replacedGeometry:Null<ResolvedLayoutItem> = null;

	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var topologyChildren:Array<Int> = NoChildIds;

	/** The widget type its style rules select on, such as "button"; set with `setStyleIdentity`. */
	public var styleType:Null<String>;

	/** The style classes it carries, which rules select on with `.class`. */
	public var styleClasses:Array<String>;

	/** The style resolved for the node in this build, or null for an unstyled node. */
	public var computedStyle:Null<ComputedStyle>;

	/** Cursor intent used while this node is hovered or holds pointer capture. */
	public var cursor:Null<CursorShape>;

	/** What assistive technology is told about the node; null for a node with nothing to say. */
	public var semantics:Null<Semantics>;

	/** Most nodes never take handlers, custom paint or decorations, so these are allocated on first use. */
	var handlers:Null<Array<HandlerEntry>>;
	var resolvedHandlers:Null<Array<(ResolvedLayoutItem) -> Void>> = null;
	var paintData:Null<RenderNodePaintData> = null;

	/**
	 * The build context that made this node, or that the frame comparison adopted it into; told when its children
	 * change, so a frame knows what it touched.
	 */
	@:allow(haxeon.ui.core.BuildContext) @:allow(haxeon.ui.core.TreeDiff) var builtBy:Null<BuildContext> = null;

	// 32-bit integer fields packed contiguously.
	var nodeFlags:Int = FLAG_HIT_SELF | FLAG_HIT_CHILDREN | FLAG_ENABLED;

	/** The widget this node renders, which events and focus name it by. */
	public private(set) var id:NodeId;

	/** The node's numeric ID (`id.value`), unique within its tree: positive. */
	public private(set) var nodeId:Int;

	/** Controls GPU raster reuse for this node's custom paint. */
	public var cachePolicy:CachePolicy;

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
	public private(set) var marks:Int = 0;

	/** Interaction state (hover, press, focus) of the widget, which routing keeps current. */
	public var states:StyleState = StyleState.empty();

	/** Categories raised while this node was compared with its prior frame. */
	public private(set) var invalidationFlags:UiDirtyFlag;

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
	/** Set by TreeDiffFrame.mark to the active mark stamp so touched-path checks avoid hash lookups. */
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var diffMarkedStamp:Int = 0;
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var topologyStamp:Int = 0;
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var topologyParentId:Int = 0;
	@:allow(haxeon.ui.core.BuildContext) var touchedEpoch:Int = -1;
	@:allow(haxeon.ui.core.BuildContext) var editRecordedEpoch:Int = -1;
	@:allow(haxeon.ui.core) var reclaimStamp:Int = 0;
	var findStamp:Int = 0;
	var _contentRevision:Int = 1;
	/** Display-list invalidation independent of native layout content. */
	public private(set) var paintRevision:Int;
	var _geometryRevision:Int = 1;
	var _compositeRevision:Int = 1;

	inline function flag(bit:Int):Bool return (nodeFlags & bit) != 0;
	inline function setFlag(bit:Int, value:Bool):Bool {
		if (value) nodeFlags |= bit;
		else nodeFlags &= ~bit;
		return value;
	}

	// Conservative subtree hint. Detaching a scope can leave an extra branch to visit,
	// but attaching one must mark every ancestor, even on an already mounted tree.
	internal var mayContainScope:Bool {
		inline get return flag(FLAG_MAY_CONTAIN_SCOPE);
		inline set(value) return setFlag(FLAG_MAY_CONTAIN_SCOPE, value);
	}

	function includeScopesOf(child:RenderNode):Void {
		if (!child.mayContainScope) return;
		var node:Null<RenderNode> = this;
		while (node != null && !node.mayContainScope) {
			node.mayContainScope = true;
			node = node.parent;
		}
	}

	/** Ordinary nodes carry no owner field; only component body roots override this method. */
	internal function scopeOwner():Null<ComponentScope> return null;
	/** A retained body root can acquire a new logical owner without allocating a replacement node. */
	internal function setScopeOwner(owner:ComponentScope):Void throw Exception("Only a reserved component root can own a render scope");
	/** Whether this node is a component body root, which can carry its owner (`setScopeOwner`). */
	internal function canOwnScope():Bool return false;

	/** What the node draws: a box, text, an image or custom content. */
	public var visualKind:LayoutVisualKind {
		inline get return switch (nodeFlags & MASK_VISUAL_KIND) >> SHIFT_VISUAL_KIND {
			case 1: LayoutVisualKind.Text;
			case 2: LayoutVisualKind.Image;
			case 3: LayoutVisualKind.Custom;
			default: LayoutVisualKind.Box;
		};
		set(value) {
			var encoded = switch value {
				case LayoutVisualKind.Text: 1;
				case LayoutVisualKind.Image: 2;
				case LayoutVisualKind.Custom: 3;
				default: 0;
			};
			var shifted = encoded << SHIFT_VISUAL_KIND;
			if ((nodeFlags & MASK_VISUAL_KIND) != shifted) {
				nodeFlags = (nodeFlags & ~MASK_VISUAL_KIND) | shifted;
				markInputs();
			}
			return value;
		}
	}

	/** Its layout and box style, resolved. */
	public var style:NodeStyle {
		inline get return styleBox.value;
		set(value) {
			if (value != styleBox.value) {
				var ctx = builtBy;
				styleBox = ctx != null ? ctx.internNodeStyle(value) : NodeStyleBox.of(value);
				markInputs();
			}
			return value;
		}
	}
	/**
	 * Behind a getter, so writing a field in place (`node.style.width = x`) is a compile error (E1027) instead of a
	 * change the node never hears of: a style changes only as a whole value, through the setter that marks it. The
	 * layout solver reads the stored value in place through the shared `NodeStyleBox`.
	 */
	@:allow(haxeon.ui.layout)
	@:allow(haxeon.ui.LayoutTransaction)
	@:allow(haxeon.ui.core)
	@:allow(haxeon.ui.semantics)
	var storedStyle:NodeStyle {
		inline get return styleBox.value;
	}

	inline function ensureTextData():RenderNodeTextData {
		var existing = textData;
		if (existing != null) return existing;
		var ctx = builtBy;
		var created = ctx != null ? ctx.acquireTextData() : RenderNodeTextData();
		textData = created;
		return created;
	}

	inline function ensureExtras():RenderNodeExtras {
		var existing = extras;
		if (existing != null) return existing;
		var ctx = builtBy;
		var created = ctx != null ? ctx.acquireExtras() : RenderNodeExtras();
		extras = created;
		return created;
	}

	/** The text a text node shows. */
	public var text:String {
		inline get {
			var td = textData;
			return td == null ? "" : td.text;
		}
		set(value) {
			var td = textData;
			if (td == null) {
				if (value == "") return value;
				td = ensureTextData();
				td.text = value;
				markInputs();
				return value;
			}
			if (td.text != value) {
				td.text = value;
				markInputs();
			}
			return value;
		}
	}

	/** How a text node's text is cut when it is wider than the width layout gives it: not, at its end, or in its middle. */
	public var truncation:TextTruncation {
		inline get {
			var td = textData;
			return td == null ? TextTruncation.None : td.truncation;
		}
		set(value) {
			var td = textData;
			if (td == null) {
				if (value == TextTruncation.None) return value;
				td = ensureTextData();
				td.truncation = value;
				markInputs();
				return value;
			}
			if (td.truncation != value) {
				td.truncation = value;
				markInputs();
			}
			return value;
		}
	}

	/** The color of that text. */
	public var textColor:Color {
		inline get {
			var td = textData;
			return td == null ? DefaultTextColor : td.textColor;
		}
		set(value) {
			var td = textData;
			if (td == null) {
				if (value == DefaultTextColor) return value;
				td = ensureTextData();
				td.textColor = value;
				markInputs();
				return value;
			}
			if (td.textColor != value) {
				td.textColor = value;
				markInputs();
			}
			return value;
		}
	}

	/**
	 * The runs of that text (ADR 0048): what shapes and paints it range by range, over its text style and color; null
	 * for plain text. Runs that change only paint lay nothing out again.
	 */
	public var textRuns:Null<TextRuns> {
		inline get {
			var td = textData;
			return td?.textRuns;
		}
		set(value) {
			var td = textData;
			if (td == null) {
				if (value == null) return value;
				td = ensureTextData();
				td.textRuns = value;
				markInputs();
				return value;
			}
			if (!TextRuns.same(value, td.textRuns)) {
				td.textRuns = value;
				markInputs();
			}
			return value;
		}
	}
	/**
	 * Most nodes never show text, so absent values use shared immutable defaults. Reading these properties allocates
	 * nothing; assigning a complete style stores its value inline in the optional text-data slot.
	 */
	public var textStyle:TextStyle {
		get return peekTextStyle();
		set(value) {
			var td = textData;
			if (td == null) {
				if (value == DefaultTextStyle) return value;
				td = ensureTextData();
				td.textStyle = value;
				markInputs();
				return value;
			}
			if (td.textStyle != value) {
				td.textStyle = value;
				markInputs();
			}
			return value;
		}
	}

	/** How that text wraps, aligns and spaces its lines. */
	public var paragraphStyle:ParagraphStyle {
		get return peekParagraphStyle();
		set(value) {
			var td = textData;
			if (td == null) {
				if (value == DefaultParagraphStyle) return value;
				td = ensureTextData();
				td.paragraphStyle = value;
				markInputs();
				return value;
			}
			if (td.paragraphStyle != value) {
				td.paragraphStyle = value;
				markInputs();
			}
			return value;
		}
	}
	/** Color is immutable, and the styles below are only ever read: every node without its own starts from these. */
	internal static final DefaultNodeStyle:NodeStyle = NodeStyle();
	internal static final DefaultTextColor:Color = Color.rgba(1.0, 1.0, 1.0, 1.0);
	internal static final DefaultTextStyle:TextStyle = TextStyle();
	internal static final DefaultParagraphStyle:ParagraphStyle = ParagraphStyle();
	/** Whether this node's own resolved bounds participate in geometric picking. */
	public var hitSelf:Bool {
		inline get return flag(FLAG_HIT_SELF);
		set(value) {
			if (value != hitSelf) {
				setFlag(FLAG_HIT_SELF, value);
				markInputs();
			}
			return value;
		}
	}
	/** Whether descendants participate in geometric picking below this node. */
	public var hitChildren:Bool {
		inline get return flag(FLAG_HIT_CHILDREN);
		set(value) {
			if (value != hitChildren) {
				setFlag(FLAG_HIT_CHILDREN, value);
				markInputs();
			}
			return value;
		}
	}
	/** Optional external content measured when this node is Custom. */
	public var intrinsicContent:Null<LayoutContent> {
		inline get {
			var ex = extras;
			return ex?.intrinsicContent;
		}
		set(value) {
			var ex = extras;
			if (ex == null) {
				if (value == null) return value;
				ex = ensureExtras();
				ex.intrinsicContent = value;
				markInputs();
				return value;
			}
			if (value != ex.intrinsicContent) {
				ex.intrinsicContent = value;
				markInputs();
			}
			return value;
		}
	}
	/** Where the layout places this node, absolutely positioned, after the flow solve; null places it at its position. */
	public var anchor:Null<LayoutAnchor> {
		inline get {
			var ex = extras;
			return ex?.anchor;
		}
		set(value) {
			var ex = extras;
			if (ex == null) {
				if (value == null) return value;
				ex = ensureExtras();
				ex.anchor = value;
				markInputs();
				return value;
			}
			if (value != ex.anchor) {
				ex.anchor = value;
				markInputs();
			}
			return value;
		}
	}
	/** For a scroll container's content, the offset layout moves it by; null for any other node. */
	public var scroll:Null<LayoutScroll> {
		inline get {
			var ex = extras;
			return ex?.scroll;
		}
		set(value) {
			var ex = extras;
			if (ex == null) {
				if (value == null) return value;
				ex = ensureExtras();
				ex.scroll = value;
				markInputs();
				return value;
			}
			if (value != ex.scroll) {
				ex.scroll = value;
				markInputs();
			}
			return value;
		}
	}
	/** For an absolutely positioned node, what places it during layout instead of its position and sizes; or null. */
	public var placer:Null<LayoutPlacer> {
		inline get {
			var ex = extras;
			return ex?.placer;
		}
		set(value) {
			var ex = extras;
			if (ex == null) {
				if (value == null) return value;
				ex = ensureExtras();
				ex.placer = value;
				markInputs();
				return value;
			}
			if (value != ex.placer) {
				ex.placer = value;
				markInputs();
			}
			return value;
		}
	}
	/**
	 * For a child of a text node, the code points of its parent's text it lies over, as a link does: layout places it at
	 * the box they cover, hides it when none of them is shown, and it takes the pointer only over their rectangles. Both
	 * -1 for a node laid out by its style; set them with `setTextRange`.
	 */
	public var textRangeStart:Int {
		inline get {
			var ex = extras;
			return ex == null ? -1 : ex.textRangeStart;
		}
	}
	/** The code point after the last of that range; -1 for a node laid out by its style. */
	public var textRangeEnd:Int {
		inline get {
			var ex = extras;
			return ex == null ? -1 : ex.textRangeEnd;
		}
	}
	/** Intrinsic input version. Sampled from an attached provider before submit; otherwise set by its caller. */
	public var measureVersion:Int {
		inline get {
			var ex = extras;
			return ex == null ? 0 : ex.measureVersion;
		}
		set(value) {
			var ex = extras;
			if (ex == null) {
				if (value == 0) return value;
				ex = ensureExtras();
				ex.measureVersion = value;
				markInputs();
				return value;
			}
			if (value != ex.measureVersion) {
				ex.measureVersion = value;
				markInputs();
			}
			return value;
		}
	}

	static final NoChildren:Array<RenderNode> = [];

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

	/** A returning node can reuse its own geometry if its next solve produces the same result. */
	@:allow(haxeon.ui.layout.LayoutSolver)
	function attachBox(box:haxeon.ui.layout.LayoutSolver.LayoutBox):Void {
		bindBox(box);
		box.item = replacedGeometry;
		replacedGeometry = null;
	}

	/**
	 * Makes `box` this node's, both ways: a solve that passes the node over still marks the node its box names, so the
	 * two never name different nodes.
	 */
	inline function bindBox(box:haxeon.ui.layout.LayoutSolver.LayoutBox):Void {
		layoutBox = box;
		box.node = this;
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
	public var resolved:Null<ResolvedLayoutItem> {
		get return resolvedPinned ? extras?.pinnedResolved : resolveFromBox();
		set(value) {
			resolvedPinned = true;
			if (value != null) ensureExtras().pinnedResolved = value;
			else if (extras != null) extras.pinnedResolved = null;
			return value;
		}
	}
	var resolvedPinned:Bool {
		inline get return flag(FLAG_RESOLVED_PINNED);
		inline set(value) return setFlag(FLAG_RESOLVED_PINNED, value);
	}

	function resolveFromBox():Null<ResolvedLayoutItem> {
		var box = layoutBox;
		if (box == null) return replacedGeometry;
		var solver = box.solver;
		return solver?.itemOfBox(box);
	}

	/** Whether layout placed the node and draws it. */
	public function isDrawn():Bool {
		if (resolvedPinned) {
			var geometry = extras?.pinnedResolved;
			return geometry != null && geometry.visible;
		}
		var box = layoutBox;
		if (box == null) {
			var geometry = replacedGeometry;
			return geometry != null && geometry.visible;
		}
		var solver = box.solver;
		return solver != null && solver.drawnOfBox(box);
	}

	/** Its bounds in viewport coordinates under its transform, unclipped, read without making its resolved item. */
	public function viewportBounds():Rect {
		if (resolvedPinned) {
			var geometry = extras?.pinnedResolved;
			return geometry == null ? Rect(0.0, 0.0, 0.0, 0.0) : geometry.viewportBounds();
		}
		var box = layoutBox;
		if (box == null) {
			var geometry = replacedGeometry;
			return geometry == null ? Rect(0.0, 0.0, 0.0, 0.0) : geometry.viewportBounds();
		}
		var solver = box.solver;
		return solver == null ? Rect(0.0, 0.0, 0.0, 0.0) : solver.boundsOfBox(box);
	}

	/** Its bounds in viewport coordinates within its clip, as laid out; empty when it is not. */
	public function clippedViewportBounds():Rect {
		if (resolvedPinned) {
			var geometry = extras?.pinnedResolved;
			return geometry == null ? Rect(0.0, 0.0, 0.0, 0.0) : geometry.clippedViewportBounds();
		}
		var box = layoutBox;
		if (box == null) {
			var geometry = replacedGeometry;
			return geometry == null ? Rect(0.0, 0.0, 0.0, 0.0) : geometry.clippedViewportBounds();
		}
		var solver = box.solver;
		return solver == null ? Rect(0.0, 0.0, 0.0, 0.0) : solver.clippedBoundsOfBox(box);
	}

	/** Whether the node currently has resolved layout geometry, checked without materializing `ResolvedLayoutItem`. */
	public function hasResolvedGeometry():Bool {
		if (resolvedPinned)
			return extras != null && extras.pinnedResolved != null;
		var box = layoutBox;
		if (box == null)
			return replacedGeometry != null;
		return box.solver != null && (box.attached || box.item != null);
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
			&& haxeon.ui.layout.LayoutSolver.before(mine, theirs);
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
		} else {
			replaced = previous;
		}
		var at = parent;
		while (at != null && at.marks & ChangedBelow == 0) {
			at.marks |= ChangedBelow;
			at = at.parent;
		}
		if (layoutBox == null) {
			var box = previous.layoutBox;
			// The node replaced keeps the geometry it last had, as callbacks may still hold it. Its box is this node's
			// even before a solve visits it: a frame that keeps its layout publishes it unvisited.
			if (box != null) {
				previous.replacedGeometry = previous.resolveFromBox();
				bindBox(box);
			}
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
		if (visualKind != other.visualKind) return false;
		if (styleBox != other.styleBox && styleBox.value != other.styleBox.value) return false;
		if (hitSelf != other.hitSelf || hitChildren != other.hitChildren
			|| contentRevision != other.contentRevision || geometryRevision != other.geometryRevision
			|| compositeRevision != other.compositeRevision) {
			return false;
		}
		var myText = textData, otherText = other.textData;
		if (myText != otherText) {
			if (text != other.text || truncation != other.truncation || textColor != other.textColor
				|| !TextRuns.same(textRuns, other.textRuns) || peekTextStyle() != other.peekTextStyle()
				|| peekParagraphStyle() != other.peekParagraphStyle()) {
				return false;
			}
		}
		var myEx = extras, otherEx = other.extras;
		if (myEx != otherEx) {
			if (intrinsicContent != other.intrinsicContent || anchor != other.anchor || scroll != other.scroll
				|| placer != other.placer || textRangeStart != other.textRangeStart
				|| textRangeEnd != other.textRangeEnd || measureVersion != other.measureVersion) {
				return false;
			}
		}
		return true;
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
		if (below) {
			for (child in children) child.clearMarks();
		}
	}

	/** Whether the node can take keyboard focus. */
	public var focusable:Bool {
		inline get return flag(FLAG_FOCUSABLE);
		inline set(value) return setFlag(FLAG_FOCUSABLE, value);
	}

	/** Whether focus stays within the node's subtree, as in a modal dialog: Tab cycles inside it. */
	public var focusTrap:Bool {
		inline get return flag(FLAG_FOCUS_TRAP);
		inline set(value) return setFlag(FLAG_FOCUS_TRAP, value);
	}

	/** Whether the node's own bounds take pointer input; computed view over `hitTestBehavior`. */
	public var hitTestSelf:Bool {
		inline get return hitTestBehavior == HitTestBehavior.Auto || hitTestBehavior == HitTestBehavior.SelfOnly;
		set(value) {
			hitTestBehavior = switch hitTestBehavior {
				case HitTestBehavior.Auto | HitTestBehavior.ChildrenOnly:
					value ? HitTestBehavior.Auto : HitTestBehavior.ChildrenOnly;
				case HitTestBehavior.SelfOnly | HitTestBehavior.None:
					value ? HitTestBehavior.SelfOnly : HitTestBehavior.None;
			};
			return value;
		}
	}

	/** Whether the node, its children, both or neither take pointer input. */
	public var hitTestBehavior:HitTestBehavior {
		inline get return switch (nodeFlags & MASK_HIT_BEHAVIOR) >> SHIFT_HIT_BEHAVIOR {
			case 1: HitTestBehavior.None;
			case 2: HitTestBehavior.SelfOnly;
			case 3: HitTestBehavior.ChildrenOnly;
			default: HitTestBehavior.Auto;
		};
		set(value) {
			var encoded = switch value {
				case HitTestBehavior.None: 1;
				case HitTestBehavior.SelfOnly: 2;
				case HitTestBehavior.ChildrenOnly: 3;
				case HitTestBehavior.Auto: 0;
			};
			nodeFlags = (nodeFlags & ~MASK_HIT_BEHAVIOR) | (encoded << SHIFT_HIT_BEHAVIOR);
			applyHitTestPolicy();
			return value;
		}
	}
	/** Committed tree topology recorded by TreeDiffFrame, avoiding a separate topology hash table. */
	internal static final NoChildIds:Array<Int> = [];

	/** Whether the node takes input; a disabled node is skipped by focus and its styles select `Disabled`. */
	public var enabled:Bool {
		inline get return flag(FLAG_ENABLED);
		inline set(value) return setFlag(FLAG_ENABLED, value);
	}

	/** Invalidate a retained custom display list without changing geometry or text. */
	public function invalidatePaint():Void {
		paintRevision++;
		invalidationFlags = UiDirtyFlag.NeedsPaint;
	}

	/** The widget's style id, which a style rule can select on with `#id`. */
	public var styleId:Null<String> {
		inline get {
			var ex = extras;
			return ex?.styleId;
		}
		set(value) {
			if (value == null) {
				if (extras != null) extras.styleId = null;
			} else {
				ensureExtras().styleId = value;
			}
			return value;
		}
	}

	/** Optional command scope contributed by this node and its focused subtree. */
	public var commandScope:Null<String> {
		inline get {
			var ex = extras;
			return ex?.commandScope;
		}
		set(value) {
			if (value == null) {
				if (extras != null) extras.commandScope = null;
			} else {
				ensureExtras().commandScope = value;
			}
			return value;
		}
	}
	/** Focused input widgets may route selected commands before consuming their keys.
	 * The predicate receives the winning command ID, after scope and binding resolution.
	 * Other keys still reach the widget; modal focus traps suppress this routing.
	 */
	public var commandShortcutFilter:Null<(String) -> Bool> {
		inline get {
			var ex = extras;
			return ex?.commandShortcutFilter;
		}
		set(value) {
			if (value == null) {
				if (extras != null) extras.commandShortcutFilter = null;
			} else {
				ensureExtras().commandShortcutFilter = value;
			}
			return value;
		}
	}

	/**
	 * Its place in the Tab order: 0 follows the tree order, a positive value comes first, in increasing order, and a
	 * negative one is left out.
	 */
	public var tabIndex:Int {
		inline get {
			var ex = extras;
			return ex == null ? 0 : ex.tabIndex;
		}
		set(value) {
			if (value == 0) {
				if (extras != null) extras.tabIndex = 0;
			} else {
				ensureExtras().tabIndex = value;
			}
			return value;
		}
	}
	/** Native hit-test behavior assigned to this node's resolved bounds. */
	public var windowDecoration:Null<WindowDecorationRegionKind> {
		inline get {
			var ex = extras;
			return ex?.windowDecoration;
		}
		set(value) {
			if (value == null) {
				if (extras != null) extras.windowDecoration = null;
			} else {
				ensureExtras().windowDecoration = value;
			}
			return value;
		}
	}
	/** Optional native cursor override for this node's window-chrome region. */
	public var windowDecorationCursor:Null<CursorShape> {
		inline get {
			var ex = extras;
			return ex?.windowDecorationCursor;
		}
		set(value) {
			if (value == null) {
				if (extras != null) extras.windowDecorationCursor = null;
			} else {
				ensureExtras().windowDecorationCursor = value;
			}
			return value;
		}
	}

	/** What its semantics read while it is shown, a value or a range that follows state; null when they read nothing. */
	public var liveSemantics:Null<LiveSemantics> {
		inline get {
			var ex = extras;
			return ex?.liveSemantics;
		}
		set(value) {
			if (value == null) {
				if (extras != null) extras.liveSemantics = null;
			} else {
				ensureExtras().liveSemantics = value;
			}
			return value;
		}
	}

	/** The value assistive technology reads for it: from its live source, if it has one, else what its semantics declare. */
	public function accessibleValue():Null<String>
		return LiveSemantics.readValue(liveSemantics, semantics?.value);
	/** Revision of paint/text content consumed by retained scene caches. */
	public var contentRevision:Int {
		inline get return _contentRevision;
		set(value) {
			if (value != _contentRevision) {
				_contentRevision = value;
				markInputs();
			}
			return value;
		}
	}
	/** Revision of resolved bounds, transforms, clips, and paint order. */
	public var geometryRevision:Int {
		inline get return _geometryRevision;
		set(value) {
			if (value != _geometryRevision) {
				_geometryRevision = value;
				markInputs();
			}
			return value;
		}
	}
	/** Revision of opacity/effects and other compositing inputs. */
	public var compositeRevision:Int {
		inline get return _compositeRevision;
		set(value) {
			if (value != _compositeRevision) {
				_compositeRevision = value;
				markInputs();
			}
			return value;
		}
	}
	inline function ensurePaintData():RenderNodePaintData {
		var existing = paintData;
		if (existing != null) return existing;
		var created = RenderNodePaintData();
		paintData = created;
		return created;
	}

	internal inline function paintHandlerCount():Int
		return paintData == null || paintData.handlers == null ? 0 : paintData.handlers.length;

	internal inline function decorationCount():Int
		return paintData == null || paintData.decorations == null ? 0 : paintData.decorations.length;
	/** Shared by every node without classes; never mutated. */
	static final NoStrings:Array<String> = [];

	/** A node for the widget `id`, drawn as `kind`, with `style` or the default layout style. */
	public function new(id:NodeId,
			kind:LayoutVisualKind = LayoutVisualKind.Box,
			?style:LayoutStyle,
			?resolved:NodeStyle) {
		if (id == null) throw Exception("Render nodes require a stable widget ID");
		this.id = id;
		this.nodeId = id.value;
		styleBox = resolved != null ? NodeStyleBox.of(resolved)
			: (style == null ? NodeStyleBox.Default : NodeStyleBox.of(NodeStyle.of(style)));
		children = NoChildren;
		parent = null;
		cachePolicy = CachePolicy.None;
		styleType = null;
		styleClasses = NoStrings;
		computedStyle = null;
		cursor = null;
		semantics = null;
		paintRevision = 1;
		invalidationFlags = InitialInvalidationFlags;
		handlers = null;
		this.visualKind = kind;
		marks = InputsChanged;
	}

	static final InitialInvalidationFlags:UiDirtyFlag = UiDirtyFlag.NeedsBuild
		| UiDirtyFlag.NeedsStyle | UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
		| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics
		| UiDirtyFlag.NeedsHitGeometry;

	/** Assigns an interned resolved style on a newly constructed node without boxing `NodeStyle`. */
	@:allow(haxeon.ui.core.BuildContext)
	@:allow(haxeon.ui.core.LiveTextBinding)
	inline function setInitialStyleBox(value:NodeStyleBox):Void
		styleBox = value;

	/** Marks this node as created by `BuildContext` and eligible for post-commit pooling when superseded. */
	@:allow(haxeon.ui.core)
	inline function markPoolable():Void setFlag(FLAG_POOLABLE, true);

	/** Permanently opts this node out of pooling (e.g. when referenced by a live binding or `replacedBy` chain). */
	@:allow(haxeon.ui.core)
	inline function clearPoolable():Void setFlag(FLAG_POOLABLE, false);

	/** Pool classification: 1 for plain `RenderNode`, 2 for `ScopeRootNode`, 0 for non-poolable subclasses. */
	@:allow(haxeon.ui.core)
	function reuseKind():Int return 1;

	/** Whether this detached node holds no active layout, transaction, paint, or forwarding-chain state. */
	@:allow(haxeon.ui.core)
	inline function canRecycle():Bool {
		return flag(FLAG_POOLABLE) && submittedGeneration == 0 && layoutBox == null && replaced == null
			&& !resolvedPinned && paintData == null
			&& (extras == null || (extras.replacedBy == null && extras.intrinsicContent == null));
	}

	/**
	 * Wipes every field and returns reusable internal bags to `context`'s pools before this node enters the spare
	 * list, so zero stale state or GC roots survive across reuses.
	 */
	@:allow(haxeon.ui.core)
	function resetForPool(context:BuildContext):Void {
		var td = textData;
		if (td != null) {
			textData = null;
			context.releaseTextData(td);
		}
		var ex = extras;
		if (ex != null) {
			extras = null;
			context.releaseExtras(ex);
		}
		if (children != NoChildren) {
			var oldChildren = children;
			children = NoChildren;
			context.releaseChildren(oldChildren);
		}
		var oldHandlers = handlers;
		if (oldHandlers != null) {
			handlers = null;
			context.releaseHandlers(oldHandlers);
		}
		if (topologyChildren != NoChildIds) {
			if (topologyChildren.length <= 64) topologyChildren.truncate(0);
			else topologyChildren = NoChildIds;
		}
		styleBox = NodeStyleBox.Default;
		parent = null;
		removedChildren = null;
		replaced = null;
		layoutBox = null;
		replacedGeometry = null;
		styleType = null;
		styleClasses = NoStrings;
		computedStyle = null;
		cursor = null;
		semantics = null;
		resolvedHandlers = null;
		paintData = null;
		builtBy = null;
		nodeFlags = FLAG_HIT_SELF | FLAG_HIT_CHILDREN | FLAG_ENABLED | FLAG_POOLABLE;
		cachePolicy = CachePolicy.None;
		marks = InputsChanged;
		states = StyleState.empty();
		invalidationFlags = InitialInvalidationFlags;
		encodeStamp = 0;
		recordedStamp = 0;
		parentStamp = 0;
		submittedGeneration = 0;
		diffMarkedStamp = 0;
		topologyStamp = 0;
		topologyParentId = 0;
		touchedEpoch = -1;
		editRecordedEpoch = -1;
		reclaimStamp = 0;
		findStamp = 0;
		_contentRevision = 1;
		paintRevision = 1;
		_geometryRevision = 1;
		_compositeRevision = 1;
	}

	/** Reinitializes a wiped pooled node with a new identity, visual kind, and resolved style box. */
	@:allow(haxeon.ui.core)
	function reuse(id:NodeId, kind:LayoutVisualKind, box:NodeStyleBox):Void {
		this.id = id;
		this.nodeId = id.value;
		styleBox = box;
		var encoded = switch kind {
			case LayoutVisualKind.Text: 1;
			case LayoutVisualKind.Image: 2;
			case LayoutVisualKind.Custom: 3;
			default: 0;
		};
		nodeFlags = FLAG_HIT_SELF | FLAG_HIT_CHILDREN | FLAG_ENABLED | FLAG_POOLABLE
			| (encoded << SHIFT_VISUAL_KIND);
		marks = InputsChanged;
	}

	/** Text style value: the node's own, or the shared immutable default. Allocates nothing. */
	public function peekTextStyle():TextStyle {
		var td = textData;
		return td == null ? DefaultTextStyle : td.textStyle;
	}

	/** Paragraph style value: the node's own, or the shared immutable default. Allocates nothing. */
	public function peekParagraphStyle():ParagraphStyle {
		var td = textData;
		return td == null ? DefaultParagraphStyle : td.paragraphStyle;
	}

	/** Copy immutable typography into a comparison prior without allocating default styles for boxes. */
	public function copyTextStylesTo(target:RenderNode):Void {
		var td = textData;
		if (td == null) {
			var targetTd = target.textData;
			if (targetTd != null) {
				targetTd.textStyle = DefaultTextStyle;
				targetTd.paragraphStyle = DefaultParagraphStyle;
			}
		} else {
			var targetTd = target.ensureTextData();
			targetTd.textStyle = td.textStyle;
			targetTd.paragraphStyle = td.paragraphStyle;
		}
	}

	/** A box node. */
	public static function box(id:Int, ?style:LayoutStyle):RenderNode
		return RenderNode(NodeId(id), LayoutVisualKind.Box, style);

	/** A text node showing `value`. */
	public static function textNode(id:Int, value:String, ?style:LayoutStyle):RenderNode {
		var node = RenderNode(NodeId(id), LayoutVisualKind.Text, style);
		node.text = value ?? "";
		return node;
	}

	/** Creates a Custom node backed by a reusable intrinsic content provider. */
	public static function custom(id:Int, content:LayoutContent, ?style:LayoutStyle):RenderNode {
		if (content == null)
			throw Exception("Custom layout nodes require intrinsic content");
		var node = RenderNode(NodeId(id), LayoutVisualKind.Custom, style);
		node.intrinsicContent = content;
		return node;
	}

	/** Records what its style rules select on; `BuildContext.styled` does this for a styled node. */
	public function setStyleIdentity(identity:haxeon.ui.style.StyleIdentity):RenderNode {
		styleType = identity.type;
		styleId = identity.id;
		styleClasses = identity.classes;
		return this;
	}

	inline function childrenChanged():Void {
		var context = builtBy;
		context?.touch(this);
	}

	/**
	 * Adds `root`, a node made here or the root a view's build returned, as the node's last child, and returns it. Throws
	 * when it already has a parent or contains this node.
	 */
	public function add(root:ViewRoot):RenderNode {
		var child = root.node();
		if (child == null
			|| child == this
			|| child.parent != null) {
			throw Exception("A render node must have one parent and cannot contain itself");
		}
		var ancestor:Null<RenderNode> = this;
		while (ancestor != null) {
			if (ancestor == child) throw Exception("Render tree contains a cycle");
			ancestor = ancestor.parent;
		}
		includeScopesOf(child);
		child.parent = this;
		if (children == NoChildren) {
			var ctx = builtBy;
			children = ctx != null ? ctx.acquireChildren() : [];
		}
		children.push(child);
		markChildren();
		attached(child);
		childrenChanged();
		return child;
	}

	/** Inserts an unparented child at a stable slot in the render tree. */
	public function insertChild(index:Int, child:RenderNode):RenderNode {
		if (index < 0 || index > children.length) throw Exception("A child insertion requires a valid slot");
		if (child == null
			|| child == this
			|| child.parent != null) {
			throw Exception("A render node must have one parent and cannot contain itself");
		}
		var ancestor:Null<RenderNode> = this;
		while (ancestor != null) {
			if (ancestor == child) throw Exception("Render tree contains a cycle");
			ancestor = ancestor.parent;
		}
		if (children == NoChildren) {
			var ctx = builtBy;
			children = ctx != null ? ctx.acquireChildren() : [];
		}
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
	public var replacedBy:Null<RenderNode> {
		inline get {
			var ex = extras;
			return ex?.replacedBy;
		}
		set(value) {
			if (value == null) {
				if (extras != null) extras.replacedBy = null;
			} else {
				clearPoolable();
				ensureExtras().replacedBy = value;
			}
			return value;
		}
	}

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
		if (owner == null) throw Exception("Only a node with a parent can be replaced in place");
		owner.replaceChild(this, next);
		replacedBy = next;
		return next;
	}

	/** Replaces one child without redirecting references to the removed node. */
	public function replaceChild(previous:RenderNode, next:RenderNode):RenderNode {
		if (previous == null
			|| previous.parent != this) {
			throw Exception("A replaced child must belong to this render node");
		}
		if (next == null
			|| next == this
			|| next.parent != null) {
			throw Exception("A replacement render node must be a fresh, unparented node");
		}
		var ancestor:Null<RenderNode> = this;
		while (ancestor != null) {
			if (ancestor == next) throw Exception("Render tree contains a cycle");
			ancestor = ancestor.parent;
		}
		var index = children.indexOf(previous);
		if (index < 0) throw Exception("Render tree is inconsistent: node is missing from its parent");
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

	static final fingerprintHash:KeyHash = KeyHash();

	/**
	 * A hash of what this node shows and how it lays out, from what the frame comparison reads. A debug check compares it
	 * across frames to find changes to the submitted tree that nobody announced (UiContext.verifyRetentionEvery).
	 */
	public function fingerprint():Int {
		return fingerprintText(text, semantics?.label);
	}

	/** Inputs before a leaf's explicitly owned live updates; other inputs remain fully checked. */
	public function submittedFingerprint():Int return fingerprint();

	internal function fingerprintText(text:Null<String>, label:Null<String>):Int {
		var hash = fingerprintHash.reset();
		hash.addInt(styleBox.fingerprint).addInt(visualKind.rawValue).addString(text)
			.addInt(measureVersion).addInt(textRangeStart).addInt(textRangeEnd).addBool(hitTestSelf).addBool(focusable)
			.addBool(enabled).addString(label);
		var td = textData;
		if (td != null) {
			hash.addInt(std.Hashing.hash(td.textColor));
			var runs = td.textRuns;
			if (runs != null) hash.addInt(runs.fingerprint());
		} else {
			hash.addInt(DefaultTextColorHash);
		}
		hash.addInt(children.length);
		return hash.a ^ (hash.b * 31);
	}

	static final DefaultTextColorHash:Int = std.Hashing.hash(DefaultTextColor);

	/**
	 * A detached copy of what the frame comparison reads from this node (style, layout inputs, hit testing, semantics, revisions,
	 * parent and child order), taken before the node is changed in place so the change is still seen as one.
	 */
	public function snapshotForCompare(?reuse:RenderNode):RenderNode {
		var prior:RenderNode = reuse != null && reuse != this ? reuse : RenderNode(id, visualKind);
		// Detach `prior` before copying any layout/revision fields so setters' `markInputs()`
		// never walks up a live `parent` and corrupts `ChangedBelow` on the submitted tree.
		prior.parent = null;
		prior.styleBox = styleBox;
		prior.visualKind = visualKind;
		prior.computedStyle = computedStyle;
		prior.states = states;
		var td = textData;
		if (td == null) {
			prior.textData = null;
		} else {
			var priorTd = prior.ensureTextData();
			priorTd.text = td.text;
			priorTd.truncation = td.truncation;
			priorTd.textColor = td.textColor;
			priorTd.textRuns = td.textRuns;
			priorTd.textStyle = td.textStyle;
			priorTd.paragraphStyle = td.paragraphStyle;
		}
		var ex = extras;
		if (ex == null) {
			if (prior.extras != null) prior.extras = null;
		} else {
			prior.measureVersion = ex.measureVersion;
			prior.intrinsicContent = ex.intrinsicContent;
			prior.anchor = ex.anchor;
			prior.scroll = ex.scroll;
			prior.placer = ex.placer;
			prior.ensureExtras().textRangeStart = ex.textRangeStart;
			prior.ensureExtras().textRangeEnd = ex.textRangeEnd;
			prior.liveSemantics = ex.liveSemantics;
			prior.tabIndex = ex.tabIndex;
		}
		if (children.length == 0) {
			if (prior.children != NoChildren) prior.children.truncate(0);
		} else {
			if (prior.children == NoChildren) prior.children = [];
			var kept = prior.children;
			kept.truncate(children.length);
			for (index in 0...children.length) {
				if (index < kept.length) kept[index] = children[index];
				else kept.push(children[index]);
			}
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
		prior.resolvedPinned = false;
		if (prior.extras != null) prior.extras.pinnedResolved = null;
		prior.parent = parent;
		return prior;
	}

	/** Converts a point in this node's local space into viewport/global space. */
	public function localToGlobal(point:Point):Point return requireResolved().localToViewport(point);

	/** Converts a viewport/global point into this node's local space. */
	public function globalToLocal(point:Point):Point return requireResolved().viewportToLocal(point);

	/** Converts a point from this node's local space into another node's local space. */
	public function localToNode(point:Point, other:RenderNode):Point {
		if (other == null) throw Exception("Coordinate conversion requires another render node");
		return other.globalToLocal(localToGlobal(point));
	}

	/** The node's bounds in its own coordinates. Throws before layout. */
	public function localBounds():Rect return requireResolved().localBounds();

	/** The node's bounds in viewport coordinates. Throws before layout. */
	public function globalBounds():Rect {
		if (!hasResolvedGeometry())
			throw Exception("Render node has no resolved geometry; submit the UI first");
		return viewportBounds();
	}

	/**
	 * Whether `point`, in viewport coordinates, falls on the node, its clipping and shape included. Throws before
	 * layout.
	 */
	public function containsGlobalPoint(point:Point):Bool {
		if (point == null) throw Exception("Global points cannot be null");
		return requireResolved().hitTest(point.x, point.y);
	}

	/** Sets the typography and color the node's text is laid out and drawn with. */
	internal function applyTextComponents(text:TextStyle,
			paragraph:ParagraphStyle,
			color:Color):RenderNode {
		textColor = color;
		textStyle = text;
		paragraphStyle = paragraph;
		return this;
	}

	/** Capture listeners run before target delivery. Non-bubbling focus events still capture root to target;
	 * a target's default listener runs once, and an ancestor's default listener does not run for them. */
	public function on(kind:UiEventKind, escaping handler:(UiEvent) -> Void,
			phase:UiEventPhase = UiEventPhase.Bubble):RenderNode {
		return addHandler(kind, handler, deliveryPhase(phase));
	}

	/** A target-only bubble listener keeps its normal order after target-phase listeners. */
	internal function onTargetBubble(kind:UiEventKind,
			escaping handler:(UiEvent) -> Void):RenderNode {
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

	function addHandler(kind:UiEventKind, escaping handler:(UiEvent) -> Void, phase:HandlerPhase,
			primaryClickAlso:Bool = false):RenderNode {
		if (kind == null || handler == null) throw Exception("Event handlers require a kind and callback");
		var ctx = builtBy;
		var entry = ctx != null ? ctx.acquireHandlerEntry(kind, phase, handler, primaryClickAlso)
			: HandlerEntry(kind, phase, handler, primaryClickAlso);
		var list = handlers;
		if (list == null) {
			var created = ctx != null ? ctx.acquireHandlers() : [];
			handlers = created;
			created.push(entry);
		} else {
			list.push(entry);
		}
		return this;
	}

	/** Primary pointer clicks and semantic activation (keyboard/accessibility).
	 * Other mouse buttons remain available to raw Click/context-menu handlers.
	 */
	public function onActivate(escaping handler:(UiEvent) -> Void,
			phase:UiEventPhase = UiEventPhase.Bubble):RenderNode {
		if (handler == null) throw Exception("Activation handlers require a callback");
		return addHandler(UiEventKind.Activate, handler, deliveryPhase(phase), true);
	}

	/** Runs when a pointer press targets a node outside this node's subtree. */
	public function onPointerDownOutside(escaping handler:(UiEvent) -> Void):RenderNode {
		if (handler == null) throw Exception("Outside pointer handlers require a callback");
		var ex = ensureExtras();
		var list = ex.outsidePointerDownHandlers;
		if (list == null) ex.outsidePointerDownHandlers = list = [];
		list.push(handler);
		return this;
	}

	internal inline function handlerCount():Int return handlers == null ? 0 : handlers.length;

	internal inline function outsidePointerDownHandlerCount():Int {
		var ex = extras;
		return ex == null || ex.outsidePointerDownHandlers == null ? 0 : ex.outsidePointerDownHandlers.length;
	}

	internal inline function resolvedHandlerCount():Int
		return resolvedHandlers == null ? 0 : resolvedHandlers.length;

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
	public function onResolved(escaping handler:(ResolvedLayoutItem) -> Void):RenderNode {
		if (handler == null) throw Exception("Resolved geometry handlers cannot be null");
		if (resolvedHandlers == null) resolvedHandlers = [handler];
		else resolvedHandlers.push(handler);
		return this;
	}

	/** Assigns this node's bounds to the native window-chrome hit-test map. */
	public function setWindowDecoration(kind:WindowDecorationRegionKind, ?decorationCursor:CursorShape):RenderNode {
		if (kind == null) throw Exception("Window decoration regions require a kind");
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
	 * Adds a custom paint callback. The callback draws in node-local coordinates with (0, 0) at the node's top-left
	 * corner; native layout owns placement, transforms, and ancestor clipping. Its display list is kept until the node is
	 * built again, restyled, resized or `invalidatePaint`ed, or a reactive value it read as it painted changes: what else it
	 * reads must not change while the node is shown.
	 */
	public function onPaint(escaping handler:(Canvas, ResolvedLayoutItem) -> Void):RenderNode {
		if (visualKind != LayoutVisualKind.Custom)
			throw Exception("Custom paint handlers require a Custom render node");
		if (handler == null) throw Exception("Render paint handlers cannot be null");
		CustomPaintCache.enable();
		var data = ensurePaintData();
		var handlersList = data.handlers;
		if (handlersList == null) data.handlers = handlersList = [];
		handlersList.push(handler);
		data.changed();
		return this;
	}

	/** Adds a decoration, kept as `onPaint`'s callbacks are. */
	public function addDecoration(decoration:Decoration):RenderNode {
		if (visualKind != LayoutVisualKind.Custom)
			throw Exception("Render decorations require a Custom render node");
		if (decoration == null) throw Exception("Render decorations cannot be null");
		CustomPaintCache.enable();
		var data = ensurePaintData();
		var decoList = data.decorations;
		if (decoList == null) data.decorations = decoList = [];
		decoList.push(decoration);
		data.changed();
		return this;
	}

	/** What this node's own callbacks and decorations are: another value when they change, or on another node. */
	@:allow(haxeon.ui.core.CustomPaintCache) inline function paintInputs():Int
		return paintData == null ? 0 : paintData.serial;

	@:allow(haxeon.ui.core.UiContext) @:allow(haxeon.ui.core.CustomPaintCache) function hasPaintHandler():Bool {
		var data = paintData;
		return (data != null && (data.handlers != null || data.decorations != null)) || hasStyleDecorations();
	}

	/** Normalize styled boxes before comparing or submitting native layout. */
	@:allow(haxeon.ui.core.TreeDiff) function syncPaintKind():Void {
		if (!hasPaintHandler() || visualKind == LayoutVisualKind.Custom) return;
		if (visualKind
			!= LayoutVisualKind.Box) {
			throw Exception("Custom decorations require a Box or Custom render node (" + styleType + ")");
		}
		visualKind = LayoutVisualKind.Custom;
	}

	/** Lays this node, a child of a text node, over the code points `start` to `end` of its parent's text. */
	public function setTextRange(start:Int, end:Int):Void {
		if (start < 0 || end <= start) throw Exception("A text range needs a nonempty range of code points");
		var ex = ensureExtras();
		if (start != ex.textRangeStart || end != ex.textRangeEnd) {
			ex.textRangeStart = start;
			ex.textRangeEnd = end;
			markInputs();
		}
	}

	/** Whether layout places it over a range of its parent's text (`setTextRange`). */
	public inline function hasTextRange():Bool
		return textRangeEnd > 0;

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

	/** The value of the decorations this node's style paints, or null when it paints none. */
	@:allow(haxeon.ui.core.CustomPaintCache) function styleDecorationsKey():Null<String> {
		var style = computedStyle;
		var chain = style?.getDecorationsReadOnly();
		if (style == null || chain == null || chain.decorations.length == 0) return null;
		var radii = style.getRadii(StyleProperty.Radius);
		return chain.cacheKey() + '|r:${radii.topLeft},${radii.topRight},${radii.bottomRight},${radii.bottomLeft}';
	}

	/** Fingerprint for local compositor metadata; transforms are native placement. */
	@:allow(haxeon.ui.core.CustomPaintCache) function retainedCompositeKey():Null<String> {
		if (!hasCompositePaint()) return null;
		var style = computedStyle ?? ComputedStyle.empty();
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
		var list = resolvedHandlers;
		if (list == null) return;
		var item = resolved;
		if (item != null) {
			for (handler in list) {
				ReactiveRuntime.withoutTracking1(handler, item);
			}
		}
	}

	@:allow(haxeon.ui.core) function hasShadowDecoration():Bool {
		var style = computedStyle;
		var styleDecorations = style?.getDecorationsReadOnly();
		if (style != null && styleDecorations != null && nativeShadowDecoration() == null) {
			for (decoration in styleDecorations.decorations) {
				if (decoration.kind == DecorationKind.Shadow) return true;
			}
		}
		var data = paintData;
		var decoList = data?.decorations;
		if (decoList != null) {
			for (decoration in decoList) {
				if (decoration.kind == DecorationKind.Shadow) return true;
			}
		}
		return false;
	}

	@:allow(haxeon.ui.core.CustomPaintCache) function paintContent(canvas:Canvas):Bool {
		var item = resolved;
		if (item == null || !isDrawn() || !hasPaintHandler()) return false;
		var started = RenderCost.time(), encodedBefore = RenderCost.encode;
		var style = computedStyle;
		var styleDecorations = style?.getDecorationsReadOnly();
		var noNativeShadow = nativeShadowDecoration() == null;
		var data = paintData;
		var decoList = data?.decorations;
		var handlersList = data?.handlers;
		if (hasShadowDecoration()) {
			// Outer shadows paint outside the node's own box (clipped only by ancestor clips), while
			// non-shadow decorations and custom painters stay clipped to node-local bounds.
			if (style != null && styleDecorations != null && noNativeShadow) {
				for (decoration in styleDecorations.decorations) {
					if (decoration.kind == DecorationKind.Shadow) decoration.paint(canvas, item, style);
				}
			}
			if (decoList != null && decoList.length > 0) {
				var decorationStyle = style ?? ComputedStyle.empty();
				for (decoration in decoList) {
					if (decoration.kind == DecorationKind.Shadow) decoration.paint(canvas, item, decorationStyle);
				}
			}
			canvas.withState(target -> {
				target.clip(Rect(0.0, 0.0, item.width, item.height));
				if (style != null && styleDecorations != null && noNativeShadow) {
					for (decoration in styleDecorations.decorations) {
						if (decoration.kind != DecorationKind.Shadow) decoration.paint(target, item, style);
					}
				}
				if (decoList != null && decoList.length > 0) {
					var decorationStyle = style ?? ComputedStyle.empty();
					for (decoration in decoList) {
						if (decoration.kind != DecorationKind.Shadow) decoration.paint(target, item, decorationStyle);
					}
				}
				if (handlersList != null) {
					for (handler in handlersList) handler(target, item);
				}
			});
		} else {
			if (style != null && styleDecorations != null && noNativeShadow) {
				for (decoration in styleDecorations.decorations) decoration.paint(canvas, item, style);
			}
			if (decoList != null && decoList.length > 0) {
				var decorationStyle = style ?? ComputedStyle.empty();
				for (decoration in decoList) decoration.paint(canvas, item, decorationStyle);
			}
			if (handlersList != null) {
				for (handler in handlersList) handler(canvas, item);
			}
		}
		if (RenderCost.enabled) {
			RenderCost.callbacks += PlatformClock.now() - started
				- (RenderCost.encode - encodedBefore);
		}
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
		var style = computedStyle ?? ComputedStyle.empty();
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
			var content:(Canvas) -> Void = (target:Canvas) -> {
				paintContent(target);
			};
			var style = computedStyle ?? ComputedStyle.empty();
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
	@:allow(haxeon.ui.LayoutTransaction) function nativeShadowDecoration():Null<haxeon.ui.style.Decoration.ShadowDecoration> {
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
		if (chain != null) {
			for (decoration in chain.decorations) {
				if (decoration.kind == DecorationKind.Shadow)
					return false;
			}
		}
		return true;
	}

	/**
	 * Whether the style's border properties draw a border of their own: a visible `borderWidth` and `borderColor`, and no
	 * explicit border decoration, which would draw it instead. Painted natively over the background and under the children.
	 */
	@:allow(haxeon.ui.LayoutTransaction) function hasStyleBorder():Bool {
		var style = computedStyle;
		if (style == null || style.getNumber(StyleProperty.BorderWidth) <= 0.0
			|| style.getColor(StyleProperty.BorderColor).alpha <= 0.0) {
			return false;
		}
		var chain = style.getDecorationsReadOnly();
		if (chain != null) {
			for (decoration in chain.decorations) {
				if (decoration.kind == DecorationKind.Border)
					return false;
			}
		}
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
				|| diff.impact.contains(StyleImpact.TextLayout)) {
				contentChanged = true;
			}
			if (diff.impact.contains(StyleImpact.Layout) || diff.impact.contains(StyleImpact.TextLayout)
				|| diff.impact.contains(StyleImpact.HitGeometry)) {
				geometryChanged = true;
			}
			if (diff.impact.contains(StyleImpact.Composite)) compositeChanged = true;
		}

		var rawFlags = layoutInputDiffFlags(previous);
		invalidationFlags |= rawFlags;
		if (rawFlags.contains(UiDirtyFlag.NeedsPaint)
			|| rawFlags.contains(UiDirtyFlag.NeedsTextLayout)) {
			contentChanged = true;
		}
		if (rawFlags.contains(UiDirtyFlag.NeedsLayout) || rawFlags.contains(UiDirtyFlag.NeedsTextLayout)
			|| rawFlags.contains(UiDirtyFlag.NeedsHitGeometry)) {
			geometryChanged = true;
		}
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
		// Runs over the same text: shaping runs lay it out again, paint runs only paint it again (ADR 0048).
		if (!TextRuns.sameShaping(textRuns, previous.textRuns)) {
			contentChanged = true;
			geometryChanged = true;
			invalidationFlags |= UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint;
		} else if (!TextRuns.samePaint(textRuns, previous.textRuns)) {
			contentChanged = true;
			invalidationFlags |= UiDirtyFlag.NeedsPaint;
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
		if (semantics != previous.semantics || liveSemantics != previous.liveSemantics || enabled != previous.enabled
			|| focusable != previous.focusable || focusTrap
			!= previous.focusTrap || tabIndex != previous.tabIndex) {
			invalidationFlags |= UiDirtyFlag.NeedsSemantics;
		}
		if (contentChanged) {
			contentRevision++;
			paintRevision++;
		}
		if (geometryChanged) geometryRevision++;
		if (compositeChanged) compositeRevision++;
		invalidationFlags |= preserved;
	}

	/** LayoutStyle fields by what a change to them invalidates; every field is in at least one (styleFieldsClassified). */
	static final StyleLayoutFields:Int = std.Diff.bit(\NodeStyle.width) | std.Diff.bit(\NodeStyle.height)
		| std.Diff.bit(\NodeStyle.aspectRatio) | std.Diff.bit(\NodeStyle.direction)
		| std.Diff.bit(\NodeStyle.childAlignX) | std.Diff.bit(\NodeStyle.childAlignY)
		| std.Diff.bit(\NodeStyle.childDistribution) | std.Diff.bit(\NodeStyle.positioning)
		| std.Diff.bit(\NodeStyle.wrapMode) | std.Diff.bit(\NodeStyle.lineDistribution)
		| std.Diff.bit(\NodeStyle.rowGap)
		| std.Diff.bit(\NodeStyle.columnGap) | std.Diff.bit(\NodeStyle.alignSelfX)
		| std.Diff.bit(\NodeStyle.alignSelfY) | std.Diff.bit(\NodeStyle.grid) | std.Diff.bit(\NodeStyle.gridItem)
		| std.Diff.bit(\NodeStyle.positionX) | std.Diff.bit(\NodeStyle.positionY)
		| std.Diff.bit(\NodeStyle.padding) | std.Diff.bit(\NodeStyle.childGap);
	static final StyleHitFields:Int = std.Diff.bit(\NodeStyle.zIndex) | std.Diff.bit(\NodeStyle.clipToParent)
		| std.Diff.bit(\NodeStyle.overlay) | std.Diff.bit(\NodeStyle.clipHorizontal)
		| std.Diff.bit(\NodeStyle.clipVertical) | std.Diff.bit(\NodeStyle.visible);
	static final StylePaintFields:Int = StyleHitFields | std.Diff.bit(\NodeStyle.background)
		| std.Diff.bit(\NodeStyle.radius);
	static final StyleTransformFields:Int = std.Diff.bit(\NodeStyle.transform)
		| std.Diff.bit(\NodeStyle.transformOriginX) | std.Diff.bit(\NodeStyle.transformOriginY);

	/** Whether every NodeStyle field invalidates something when it changes: a new field must join a group above. */
	public static function styleFieldsClassified():Bool return (StyleLayoutFields
		| StylePaintFields | StyleHitFields | StyleTransformFields) == std.Diff.all<NodeStyle>();

	/** Classifies concrete RenderNode mutations that bypass computed styles. */
	function layoutInputDiffFlags(previous:RenderNode):UiDirtyFlag {
		var flags = UiDirtyFlag.empty();
		// Generated from LayoutStyle's fields (std.Diff); styleFieldsClassified checks each is in a group below.
		var changed = previous.styleBox == styleBox ? 0 : std.Diff.mask(previous.styleBox.value, styleBox.value);
		if ((changed & StyleLayoutFields) != 0) flags |= UiDirtyFlag.NeedsLayout;
		if ((changed & StylePaintFields) != 0) flags |= UiDirtyFlag.NeedsPaint;
		if ((changed & StyleHitFields) != 0) flags |= UiDirtyFlag.NeedsHitGeometry;
		if ((changed & StyleTransformFields) != 0) flags |= UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsHitGeometry;
		if (previous.textData != textData) {
			if (!std.Equality.equals(previous.textColor, textColor))
				flags |= UiDirtyFlag.NeedsPaint;
			if (!std.Equality.equals(previous.peekTextStyle(), peekTextStyle())
				|| !std.Equality.equals(previous.peekParagraphStyle(), peekParagraphStyle())) {
				flags |= UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsLayout;
			}
		}
		return flags;
	}

	@:allow(haxeon.ui.core.EventDispatcher) function invoke(event:UiEvent):Void {
		if (event.phase == UiEventPhase.Target) {
			invokePhase(event, UiEventPhase.Target);
			if (!event.immediatePropagationStopped) invokePhase(event, UiEventPhase.Bubble);
		} else {
			invokePhase(event, event.phase);
		}
	}

	/** Whether this node can observe the routed event in its position on the path. */
	@:allow(haxeon.ui.core.EventDispatcher) function hasEventHandler(kind:UiEventKind, target:Bool):Bool {
		var entries = handlers;
		if (entries != null) {
			for (entry in entries) {
				if ((entry.kind == kind
					|| (entry.primaryClickAlso && kind == UiEventKind.Click)) && (target
					? entry.phase != CaptureHandler : (entry.phase == CaptureHandler || entry.phase == BubbleHandler)))
					{
					return true;
				}
			}
		}
		return false;
	}

	@:allow(haxeon.ui.core.EventDispatcher) inline function hasPointerDownOutsideHandlers():Bool {
		var ex = extras;
		return ex != null && ex.outsidePointerDownHandlers != null;
	}

	@:allow(haxeon.ui.core.EventDispatcher) function invokePointerDownOutside(event:UiEvent):Void {
		var ex = extras;
		var list = ex?.outsidePointerDownHandlers;
		if (list == null) return;
		for (handler in list) {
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
				&& !(entry.phase == TargetBubbleHandler && phase == UiEventPhase.Bubble && event.target.equals(id)))) {
				continue;
			}
			var callback = entry.handler;
			if (callback != null) callback(event);
			if (event.immediatePropagationStopped) return;
		}
	}

	/** The node of the widget `id` in this subtree, or null. */
	public function find(id:NodeId):Null<RenderNode> {
		if (id == null) return null;
		return findFrom(this, id, ++findCounter);
	}

	/** Identifies one find() call, so a node reached twice (a cycle, or two parents) is searched once. */
	static var findCounter:Int = 0;

	/** Pre-order search that allocates nothing: each node carries the stamp of the last search that visited it. */
	static function findFrom(node:RenderNode, id:NodeId, stamp:Int):Null<RenderNode> {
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
	public function walk(visit:(RenderNode) -> Void):Void {
		visit(this);
		for (child in children) child.walk(visit);
	}

	function requireResolved():ResolvedLayoutItem {
		if (resolved == null) throw Exception("Render node has no resolved geometry; submit the UI first");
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

/** Re-exported from `haxeon.ui.NodeStyle.NodeStyleBox`. */
internal typedef NodeStyleBox = haxeon.ui.NodeStyle.NodeStyleBox;

/** Lazily allocated text fields kept off non-text box nodes. */
internal class RenderNodeTextData {
	public var text:String = "";
	public var truncation:TextTruncation = TextTruncation.None;
	public var textColor:Color = RenderNode.DefaultTextColor;
	public var textRuns:Null<TextRuns> = null;
	public var textStyle:TextStyle = RenderNode.DefaultTextStyle;
	public var paragraphStyle:ParagraphStyle = RenderNode.DefaultParagraphStyle;

	public function new() {}

	public function reset():Void {
		text = "";
		truncation = TextTruncation.None;
		textColor = RenderNode.DefaultTextColor;
		textRuns = null;
		textStyle = RenderNode.DefaultTextStyle;
		paragraphStyle = RenderNode.DefaultParagraphStyle;
	}
}

/** Lazily allocated cold fields kept off ordinary box and text nodes. */
internal class RenderNodeExtras {
	public var intrinsicContent:Null<LayoutContent> = null;
	public var anchor:Null<LayoutAnchor> = null;
	public var scroll:Null<LayoutScroll> = null;
	public var placer:Null<LayoutPlacer> = null;
	public var textRangeStart:Int = -1;
	public var textRangeEnd:Int = -1;
	public var measureVersion:Int = 0;
	public var pinnedResolved:Null<ResolvedLayoutItem> = null;
	public var styleId:Null<String> = null;
	public var commandScope:Null<String> = null;
	public var commandShortcutFilter:Null<(String) -> Bool> = null;
	public var tabIndex:Int = 0;
	public var windowDecoration:Null<WindowDecorationRegionKind> = null;
	public var windowDecorationCursor:Null<CursorShape> = null;
	public var liveSemantics:Null<LiveSemantics> = null;
	public var outsidePointerDownHandlers:Null<Array<(UiEvent) -> Void>> = null;
	public var replacedBy:Null<RenderNode> = null;

	public function new() {}

	public function reset():Void {
		intrinsicContent = null;
		anchor = null;
		scroll = null;
		placer = null;
		textRangeStart = -1;
		textRangeEnd = -1;
		measureVersion = 0;
		pinnedResolved = null;
		styleId = null;
		commandScope = null;
		commandShortcutFilter = null;
		tabIndex = 0;
		windowDecoration = null;
		windowDecorationCursor = null;
		liveSemantics = null;
		outsidePointerDownHandlers = null;
		replacedBy = null;
	}
}

/** One event handler and the kind and phase it listens to; a node has few, so a flat list beats a map per node. */
internal class HandlerEntry {
	public var handler:Null<(UiEvent) -> Void>;

	public function new(public var kind:UiEventKind, public var phase:HandlerPhase,
			escaping handler:(UiEvent) -> Void,
			public var primaryClickAlso:Bool = false) {
		this.handler = handler;
	}

	public function rebind(kind:UiEventKind, phase:HandlerPhase,
			escaping handler:(UiEvent) -> Void, primaryClickAlso:Bool):Void {
		this.kind = kind;
		this.phase = phase;
		this.handler = handler;
		this.primaryClickAlso = primaryClickAlso;
	}

	public function clear():Void {
		handler = null;
		primaryClickAlso = false;
	}

}

/** Listener selection is distinct from the phase observed by an event handler. */
internal enum HandlerPhase {
	CaptureHandler;
	TargetHandler;
	BubbleHandler;
	TargetBubbleHandler;
}

/** Rendering cache policy for a retained custom-paint plane. */
typedef CachePolicy = NativeKitUI.UiLayoutCachePolicy;

/** Platform-independent cursor intent for a render node. */
typedef CursorShape = nativekit.ffi.NativeKitWindowTypes.NativeCursorShape;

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
	static var nextSerial:Int = 0;

	public var handlers:Null<Array<(Canvas, ResolvedLayoutItem) -> Void>> = null;
	public var decorations:Null<Array<Decoration>> = null;
	/** Another value on every change, unique across nodes: a painter's list is kept only while it holds. */
	public private(set) var serial:Int = 0;

	public function new() {}

	public function changed():Void serial = ++nextSerial;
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

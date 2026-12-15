package haxeon.ui;


import haxeon.ui.TextStyle;
import nativekit.ffi.NativeKitUI;
/** Render/layout node submitted to NativeUI. Haxe semantics live above it. */
class LayoutNode {
	/** The node's ID, unique within its tree: positive. */
	public final id:Int;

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
	public var hitSelf(default, set):Bool = true;
	/** Whether descendants participate in geometric picking below this node. */
	public var hitChildren(default, set):Bool = true;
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
	/** Paint/text revision consumed by native raster-cache identity. */
	public var contentRevision(default, set):Int = 0;
	/** Resolved bounds/transform/clip revision shared by native scene consumers. */
	public var geometryRevision(default, set):Int = 0;
	/** Opacity/effects revision shared by native scene consumers. */
	public var compositeRevision(default, set):Int = 0;
	/** Shared and empty until the first `add`, so leaves allocate no array; change it only through this node's methods. */
	public var children(default, null):Array<LayoutNode>;
	/** The node holding this one among its children, or null for a root or a detached node. */
	public var parent(default, null):Null<LayoutNode> = null;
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
	internal var removedChildren(default, null):Null<Array<LayoutNode>> = null;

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
	var replaced:Null<LayoutNode> = null;

	static final NoChildren:Array<LayoutNode> = [];
	/** Set by LayoutTransaction to the encode that last visited this node, so duplicates are found without a lookup table. */
	@:allow(haxeon.ui.LayoutTransaction)
	var encodeStamp:Int;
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

	/**
	 * Its geometry as last laid out, made when asked (ADR 0011, section 4), or null before it is laid out. A node whose
	 * place another node of its ID took keeps the geometry it last had.
	 */
	public var resolved(get, never):Null<ResolvedLayoutItem>;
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

	function get_resolved():Null<ResolvedLayoutItem> {
		var box = layoutBox;
		if (box == null) return replacedGeometry;
		var solver = box.solver;
		return solver == null ? null : @:privateAccess solver.itemOfBox(box);
	}

	/** Whether it is laid out and drawn: what `resolved.visible` says, without making the geometry. */
	public function isDrawn():Bool {
		var box = layoutBox;
		if (box == null) {
			var geometry = replacedGeometry;
			return geometry != null && geometry.visible;
		}
		var solver = box.solver;
		return solver != null && @:privateAccess solver.drawnOfBox(box);
	}

	/** Its bounds in viewport coordinates within the clip it inherits: `resolved.clippedViewportBounds()`, without the item. */
	public function clippedViewportBounds():Rect {
		var box = layoutBox;
		if (box == null) {
			var geometry = replacedGeometry;
			return geometry == null ? new Rect(0.0, 0.0, 0.0, 0.0) : geometry.clippedViewportBounds();
		}
		var solver = box.solver;
		return solver == null ? new Rect(0.0, 0.0, 0.0, 0.0) : @:privateAccess solver.clippedBoundsOfBox(box);
	}

	/** Its bounds in viewport coordinates under its world transform, unclipped, as last laid out. */
	public function viewportBounds():Rect {
		var box = layoutBox;
		if (box == null) {
			var geometry = replacedGeometry;
			return geometry == null ? new Rect(0.0, 0.0, 0.0, 0.0) : geometry.viewportBounds();
		}
		var solver = box.solver;
		if (solver == null) return new Rect(0.0, 0.0, 0.0, 0.0);
		return @:privateAccess solver.boundsOfBox(box);
	}

	/** Whether the last solve laid it out: it is in that solve's tree. */
	public function isLaidOut():Bool {
		var box = layoutBox;
		return box != null && box.attached;
	}

	/** Whether it comes before `other` in the tree the last solve laid out; both must be laid out. */
	public function precedes(other:LayoutNode):Bool {
		var mine = layoutBox, theirs = other.layoutBox;
		return mine != null && theirs != null && mine != theirs
			&& @:privateAccess haxeon.ui.layout.LayoutSolver.before(mine, theirs);
	}

	/**
	 * Takes the place of `previous`, the node of this ID this one was built to replace: its layout state, and its place in
	 * what was submitted, with this node's marks kept until `settleReplacement` narrows them to what differs. When
	 * `previous` replaced another
	 * since the publish, this one replaces that one, the node NativeKit has, so rebuilds between publishes keep no chain.
	 */
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.LayoutTransaction)
	function adopt(previous:LayoutNode):Void {
		if (previous == this || replaced != null || previous.id != id) return;
		var original = previous.replaced;
		if (original != null) {
			marks |= previous.marks & (PlacementChanged | OrderChanged);
			replaced = original;
		} else replaced = previous;
		if (layoutBox == null) {
			var box = previous.layoutBox;
			// The node replaced keeps the geometry it last had, as callbacks may still hold it.
			if (box != null) previous.replacedGeometry = previous.resolved;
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

	function sameInputs(other:LayoutNode):Bool {
		return visualKind == other.visualKind && style == other.style && text == other.text
			&& truncation == other.truncation && textColor == other.textColor
			&& peekTextStyle() == other.peekTextStyle()
			&& peekParagraphStyle() == other.peekParagraphStyle() && hitSelf == other.hitSelf
			&& hitChildren == other.hitChildren && intrinsicContent == other.intrinsicContent && anchor == other.anchor
			&& scroll == other.scroll && placer == other.placer && measureVersion == other.measureVersion
			&& contentRevision == other.contentRevision && geometryRevision == other.geometryRevision
			&& compositeRevision == other.compositeRevision;
	}

	function sameChildIds(other:LayoutNode):Bool {
		var mine = children, theirs = other.children;
		if (mine.length != theirs.length) return false;
		for (index in 0...mine.length) if (mine[index].id != theirs[index].id) return false;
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

	/** A node of `visualKind`. Throws when `id` is not positive. */
	public function new(id:Int, visualKind:LayoutVisualKind = LayoutVisualKind.Box,
			?style:LayoutStyle, ?resolved:NodeStyle) {
		if (id <= 0)
			throw "Layout node IDs must be positive";
		this.id = id;
		storedStyle = resolved != null ? resolved : (style == null ? new NodeStyle() : NodeStyle.of(style));
		encodeStamp = 0;
		children = NoChildren;
		this.visualKind = visualKind;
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
	public function copyTextStylesTo(target:LayoutNode):Void {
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

	/** Appends `child`, and returns it. */
	public function add(child:LayoutNode):LayoutNode {
		return insertChild(children.length, child);
	}

	/** Inserts `child` at `index` among the children, and returns it. Throws when it has a parent. */
	public function insertChild(index:Int, child:LayoutNode):LayoutNode {
		if (child == null || child == this)
			throw "A layout node cannot contain itself";
		var current = child.parent;
		if (current != null) throw 'Layout node ${child.id} must have one parent: it is a child of ${current.id}';
		if (index < 0 || index > children.length) throw "A child insertion requires a valid slot";
		if (children == NoChildren)
			children = [];
		children.insert(index, child);
		child.parent = this;
		markChildren();
		attached(child);
		return child;
	}

	/** Puts `next`, which has no parent, where `previous` is among the children, and returns it. */
	public function replaceChild(previous:LayoutNode, next:LayoutNode):LayoutNode {
		var index = previous == null ? -1 : children.indexOf(previous);
		if (index < 0) throw "A replaced layout child must belong to this node";
		if (next == null || next == this || next.parent != null) throw "A replacement layout node must have no parent";
		children[index] = next;
		next.parent = this;
		detached(previous);
		next.adopt(previous);
		markChildren();
		attached(next);
		return next;
	}

	/** Removes `child`. Returns whether it was a child. */
	public function remove(child:LayoutNode):Bool {
		if (child == null || children == NoChildren || !children.remove(child)) return false;
		detached(child);
		markChildren();
		return true;
	}

	/** A child marked before it was attached (a subtree built before it is added) is found below this node. */
	inline function attached(child:LayoutNode):Void {
		if (child.marks != 0) marks |= ChangedBelow;
	}

	function detached(child:LayoutNode):Void {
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
			hitSelf = value;
			markInputs();
		}
		return value;
	}

	function set_hitChildren(value:Bool):Bool {
		if (value != hitChildren) {
			hitChildren = value;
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

	/** Clears the marks of this node and of the marked subtrees below it, once every pass has read them. */
	public function clearMarks():Void {
		if (marks == 0 && removedChildren == null && replaced == null) return;
		var below = marks & (ChangedBelow | PlacedBelow) != 0;
		marks = 0;
		replaced = null;
		// A node taken out and not put back keeps its marks: what changed in it since it was laid out, which it takes
		// back with it if it returns. One moved elsewhere is cleared there.
		removedChildren = null;
		if (below) for (child in children) child.clearMarks();
	}

	/** A box node. */
	public static function box(id:Int, ?style:LayoutStyle):LayoutNode
		return new LayoutNode(id, LayoutVisualKind.Box, style);

	/** A text node showing `value`. */
	public static function textNode(id:Int, value:String, ?style:LayoutStyle):LayoutNode {
		var node = new LayoutNode(id, LayoutVisualKind.Text, style);
		node.text = value == null ? "" : value;
		return node;
	}

	/** Creates a Custom node backed by a reusable intrinsic content provider. */
	public static function custom(id:Int, content:LayoutContent, ?style:LayoutStyle):LayoutNode {
		if (content == null)
			throw "Custom layout nodes require intrinsic content";
		var node = new LayoutNode(id, LayoutVisualKind.Custom, style);
		node.intrinsicContent = content;
		return node;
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

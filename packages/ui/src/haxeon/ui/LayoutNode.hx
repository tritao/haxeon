package haxeon.ui;


import haxeon.ui.TextStyle;
/** Render/layout node submitted to NativeUI. Haxe semantics live above it. */
class LayoutNode {
	/** The node's ID, unique within its tree: positive. */
	public final id:Int;

	/** What the node draws: a box, text, an image or custom content. */
	public var visualKind(default, set):LayoutVisualKind;

	/** Its layout and box style, resolved. */
	public var style(default, set):NodeStyle;

	/** The text a text node shows. */
	public var text(default, set):String;

	/** How a text node's text is cut when it is wider than the width layout gives it: not, at its end, or in its middle. */
	public var truncation(default, set):TextTruncation;

	/** The color of that text. */
	public var textColor(default, set):Color;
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
	public var hitSelf(default, set):Bool;
	/** Whether descendants participate in geometric picking below this node. */
	public var hitChildren(default, set):Bool;
	/** Optional external content measured when this node is Custom. */
	public var intrinsicContent(default, set):Null<LayoutContent>;
	/** Where the layout places this node, absolutely positioned, after the flow solve; null places it at its position. */
	public var anchor(default, set):Null<LayoutAnchor>;
	/** For a scroll container's content, the offset layout moves it by; null for any other node. */
	public var scroll(default, set):Null<LayoutScroll>;
	/** For an absolutely positioned node, what places it during layout instead of its position and sizes; or null. */
	public var placer(default, set):Null<LayoutPlacer>;
	/** Intrinsic input version. Sampled from an attached provider before submit; otherwise set by its caller. */
	public var measureVersion(default, set):Int;
	/** Paint/text revision consumed by native raster-cache identity. */
	public var contentRevision(default, set):Int;
	/** Resolved bounds/transform/clip revision shared by native scene consumers. */
	public var geometryRevision(default, set):Int;
	/** Opacity/effects revision shared by native scene consumers. */
	public var compositeRevision(default, set):Int;
	/** Shared and empty until the first `add`, so leaves allocate no array; change it only through this node's methods. */
	public var children(default, null):Array<LayoutNode>;
	/** The node holding this one among its children, or null for a root or a detached node. */
	public var parent(default, null):Null<LayoutNode> = null;
	/**
	 * What changed since the marks were last cleared (ADR 0011, section 6): `InputsChanged` when one of this node's own
	 * inputs was set to another value, `ChildrenChanged` when its children were added, removed or replaced, and
	 * `ChangedBelow` on each ancestor of such a node, so a pass finds every change by descending the marked subtrees. `removedChildren` holds the children taken out meanwhile, which may have moved.
	 */
	public var marks(default, null):Int = 0;
	public var removedChildren(default, null):Null<Array<LayoutNode>> = null;

	public static inline final ChildrenChanged:Int = 1;
	public static inline final ChangedBelow:Int = 2;
	public static inline final InputsChanged:Int = 4;
	static final NoChildren:Array<LayoutNode> = [];
	/** Set by LayoutTransaction to the encode that last visited this node, so duplicates are found without a lookup table. */
	@:allow(haxeon.ui.LayoutTransaction)
	var encodeStamp:Int;
	/** The layout state its session's solver keeps for it (ADR 0011, section 6). */
	@:allow(haxeon.ui.layout.LayoutSolver)
	var layoutBox:Null<haxeon.ui.layout.LayoutSolver.LayoutBox> = null;

	/** Takes the layout state of `previous`, the node this one replaces with the same ID, when it has none of its own. */
	@:allow(haxeon.ui.core.TreeDiff)
	function adoptLayoutState(previous:LayoutNode):Void {
		if (previous == this || layoutBox != null) return;
		layoutBox = previous.layoutBox;
		previous.layoutBox = null;
	}

	/** A node of `visualKind`. Throws when `id` is not positive. */
	public function new(id:Int, visualKind:LayoutVisualKind = LayoutVisualKind.Box,
			?style:LayoutStyle) {
		if (id <= 0)
			throw "Layout node IDs must be positive";
		this.id = id;
		this.visualKind = visualKind;
		this.style = style == null ? new NodeStyle() : NodeStyle.of(style);
		text = "";
		textColor = DefaultTextColor;
		hitSelf = true;
		hitChildren = true;
		intrinsicContent = null;
		anchor = null;
		scroll = null;
		placer = null;
		truncation = TextTruncation.None;
		measureVersion = 0;
		contentRevision = 0;
		geometryRevision = 0;
		compositeRevision = 0;
		encodeStamp = 0;
		children = NoChildren;
	}

	function get_textStyle():TextStyle return peekTextStyle();

	function set_textStyle(value:TextStyle):TextStyle {
		var own = ownTextStyles;
		if (own == null) {
			own = new LayoutTextStyles(DefaultTextStyle, DefaultParagraphStyle);
			ownTextStyles = own;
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
			own = new LayoutTextStyles(DefaultTextStyle, DefaultParagraphStyle);
			ownTextStyles = own;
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
		markChildren();
		return next;
	}

	/** Removes `child`. Returns whether it was a child. */
	public function remove(child:LayoutNode):Bool {
		if (child == null || !children.remove(child)) return false;
		detached(child);
		markChildren();
		return true;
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

	function set_style(value:NodeStyle):NodeStyle {
		if (value != style) {
			style = value;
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
		if (marks == 0 && removedChildren == null) return;
		var below = marks & ChangedBelow != 0;
		marks = 0;
		var removed = removedChildren;
		if (removed != null) {
			removedChildren = null;
			// A node taken out and not put back keeps the marks it had, so a later return still finds them clear.
			for (child in removed) if (child.parent == null) child.clearMarks();
		}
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

package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Vertical composition over a generic box render node. */
struct Column implements View implements Equatable {
	/** The style type of its node, "column". */
	public static final Kind = new StyleType("column");

	static final SlotKey = new Key("column");

	final children:Array<Keyed>;
	final styleId:Null<String>;

	/** The column's box: its children laid out top to bottom, with its gap, padding and alignment. */
	public final style:LayoutStyle;

	static final EmptyChildren:Array<Keyed> = [];

	/**
	 * A column of `children`, each keyed so its state survives reordering; `styleId` is the ID style rules select it by.
	 * The column keeps `children` as its own: change the array after and a body holding an earlier column would compare equal
	 * to it, keeping what it built. Pass a new array for new children.
	 */
	public function new(children:Array<Keyed>, ?style:LayoutStyle, ?styleId:String) {
		this.styleId = styleId;
		this.children = children == null ? EmptyChildren : children;
		this.style = style ?? new LayoutStyle();
		this.style.direction = LayoutDirection.TopToBottom;
	}

	/** Whether `other` describes the same column: its children alike, in order (`Keyed`), and its box and style ID equal. */
	public function equals(other:Column):Bool
		return styleId == other.styleId && haxeon.Diff.mask(style, other.style) == 0
			&& LinearLayout.sameChildren(children, other.children);


	public function build(context:BuildContext):ViewRoot
		return buildWithId(context, context.keyedRootId(SlotKey, "column"));

	/** Build with an ID already claimed by a self-updating owner. */
	public function buildWithId(context:BuildContext, id:haxeon.ui.core.NodeId):RenderNode
		return LinearLayout.build(context, SlotKey, Kind, styleId, style, children, id);
}

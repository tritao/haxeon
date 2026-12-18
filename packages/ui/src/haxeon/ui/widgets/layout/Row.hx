package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.KeyedView;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;

/** Horizontal composition over a generic box render node. */
class Row implements View {
	/** The style type of its node, "row". */
	public static final Kind = new StyleType("row");

	static final Slot = new Key("row");

	final children:Array<KeyedView>;
	final styleId:Null<String>;

	/** The row's box: its children laid out left to right, with its gap, padding and alignment. */
	public final style:LayoutStyle;

	static final EmptyChildren:Array<KeyedView> = [];

	/** A row of `children`, each keyed so its state survives reordering; `styleId` is the ID style rules select it by. */
	public function new(children:Array<KeyedView>, ?style:LayoutStyle, ?styleId:String) {
		this.styleId = styleId;
		this.children = children == null ? EmptyChildren : children;
		this.style = style ?? new LayoutStyle();
		this.style.direction = LayoutDirection.LeftToRight;
	}


	public function build(context:BuildContext):ViewRoot
		return LinearLayout.build(context, Slot, Kind, styleId, style, children);
}

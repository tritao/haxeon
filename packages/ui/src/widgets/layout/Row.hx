package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;

/** Horizontal composition over a generic box render node. */
struct Row implements View implements Equatable {
	/** The style type of its node, "row". */
	public static final Kind = StyleType("row");

	static final SlotKey = Key("row");
	static final NoClasses:Array<StyleClass> = [];

	final children:Array<Keyed>;
	final styleId:Null<String>;
	final classes:Array<StyleClass>;

	/** The row's box: its children laid out left to right, with its gap, padding and alignment. */
	public final style:LayoutStyle;

	static final EmptyChildren:Array<Keyed> = [];

	/**
	 * A row of `children`, each keyed so its state survives reordering; `styleId` and `classes` are what style rules select it by.
	 * The row keeps `children` as its own: change the array after and a body holding an earlier row would compare equal
	 * to it, keeping what it built. Pass a new array for new children.
	 */
	public function new(children:Array<Keyed>, ?style:LayoutStyle, ?styleId:String, ?classes:Array<StyleClass>) {
		this.styleId = styleId;
		this.classes = classes == null || classes.length == 0 ? NoClasses : classes.copy();
		this.children = children ?? EmptyChildren;
		this.style = style ?? LayoutStyle();
		this.style.direction = LayoutDirection.LeftToRight;
	}

	public function build(context:BuildContext):ViewRoot
		return LinearLayout.build(context, SlotKey, Kind, styleId, style, children, null, classes);
}

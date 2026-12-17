package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.KeyedView;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Vertical composition over a generic box render node. */
class Column implements View {
	/** The style type of its node, "column". */
	public static final WidgetType = new StyleType("column");

	final key:Key;
	final children:Array<KeyedView>;

	/** The column's box: its children laid out top to bottom, with its gap, padding and alignment. */
	public final style:LayoutStyle;

	static final EmptyChildren:Array<KeyedView> = [];

	/** A column of `children`, each keyed so its state survives reordering. */
	public function new(key:String, children:Array<KeyedView>, ?style:LayoutStyle) {
		this.key = new Key(key);
		this.children = children == null ? EmptyChildren : children;
		this.style = style ?? new LayoutStyle();
		this.style.direction = LayoutDirection.TopToBottom;
	}


	public function build(context:BuildContext):ViewRoot
		return buildWithId(context, context.keyedRootId(key, "column"));

	/** Build with an ID already claimed by a self-updating owner. */
	public function buildWithId(context:BuildContext, id:haxeon.ui.core.WidgetId):RenderNode
		return LinearLayout.build(context, key, WidgetType, style, children, id);
}

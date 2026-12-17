package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Insets;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Adds layout-engine padding around one child view. */
class Padding implements View {
	/** The style type of its node, "padding". */
	public static final WidgetType = new StyleType("padding");

	final key:Key;
	final child:View;
	final insets:Insets;

	/** The box, with the padding set. */
	public final style:LayoutStyle;

	/** `child` with `insets` of space around it. */
	public function new(key:String, child:View, ?insets:Insets, ?style:LayoutStyle) {
		if (child == null) throw new Exception("Padding requires a child view");
		this.key = new Key(key);
		this.child = child;
		this.insets = insets == null ? new Insets(0.0, 0.0, 0.0, 0.0) : insets;
		this.style = style ?? new LayoutStyle();
		this.style.padding = this.insets;
	}


	public function build(context:BuildContext):ViewRoot
		return LinearLayout.buildSingleChild(context, key, WidgetType, style, child);
}

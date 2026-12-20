package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Insets;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Adds layout-engine padding around one child view. */
struct Padding implements View implements Equatable {
	/** The style type of its node, "padding". */
	public static final Kind = StyleType("padding");

	static final SlotKey = Key("padding");

	final child:Child;
	final styleId:Null<String>;

	/** The box, with the padding set. */
	public final style:LayoutStyle;

	/** `child` with `insets` of space around it. */
	public function new(child:View, ?insets:Insets, ?style:LayoutStyle, ?styleId:String) {
		if (child == null) throw Exception("Padding requires a child view");
		this.child = Child(child);
		this.styleId = styleId;
		this.style = style ?? LayoutStyle();
		this.style.padding = insets ?? Insets(0.0, 0.0, 0.0, 0.0);
	}


	public function build(context:BuildContext):ViewRoot
		return LinearLayout.buildSingleChild(context, SlotKey, Kind, styleId, style, child.view);
}

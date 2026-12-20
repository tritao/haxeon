package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Constrains a child's allocated width and height. */
struct SizedBox implements View implements Equatable {
	/** The style type of its node, "sized-box". */
	public static final Kind = StyleType("sized-box");

	static final SlotKey = Key("sized-box");

	final child:Child;
	final styleId:Null<String>;

	/** The box, with the width and height given. */
	public final style:LayoutStyle;

	/**
	 * `child` sized by `width` and `height`; an axis left out fits the child. `style` lays the fields it assigns over that box
	 * (a clip, say).
	 */
	public function new(child:View, ?width:LayoutAxis, ?height:LayoutAxis, ?style:LayoutStyle, ?styleId:String) {
		if (child == null) throw Exception("SizedBox requires a child view");
		this.child = Child(child);
		this.styleId = styleId;
		var box = LayoutStyle {
			width = width == null ? LayoutAxis.grow() : width,
			height = height == null ? LayoutAxis.fit() : height
		};
		this.style = box.overriddenBy(style);
	}


	public function build(context:BuildContext):ViewRoot
		return LinearLayout.buildSingleChild(context, SlotKey, Kind, styleId, style, child.view);
}

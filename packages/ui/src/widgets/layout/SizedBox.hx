package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Constrains a child's allocated width and height. */
class SizedBox implements View {
	/** The style type of its node, "sized-box". */
	public static final Kind = new StyleType("sized-box");

	static final SlotKey = new Key("sized-box");

	final styleId:Null<String>;
	final child:View;

	/** The box, with the width and height given. */
	public final style:LayoutStyle;

	/**
	 * `child` sized by `width` and `height`; an axis left out fits the child. `style` lays the fields it assigns over that box
	 * (a clip, say).
	 */
	public function new(child:View, ?width:LayoutAxis, ?height:LayoutAxis, ?style:LayoutStyle, ?styleId:String) {
		if (child == null) throw new Exception("SizedBox requires a child view");
		this.styleId = styleId;
		this.child = child;
		var box = new LayoutStyle {
			width = width == null ? LayoutAxis.grow() : width,
			height = height == null ? LayoutAxis.fit() : height
		};
		this.style = box.overriddenBy(style);
	}


	public function build(context:BuildContext):ViewRoot
		return LinearLayout.buildSingleChild(context, SlotKey, Kind, styleId, style, child);
}

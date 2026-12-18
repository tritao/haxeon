package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Places a child within its allocated box using NativeUI's axis alignment. */
class Align implements View {
	/** The style type of its node, "align". */
	public static final Kind = new StyleType("align");

	static final SlotKey = new Key("align");

	final styleId:Null<String>;
	final child:View;

	/** The box `child` is placed in. */
	public final style:LayoutStyle;

	/** `child` placed by `alignmentX` and `alignmentY` within the box, centered by default. Throws without a child. */
	public function new(child:View,
			alignmentX:LayoutAlignmentX = LayoutAlignmentX.Center,
			alignmentY:LayoutAlignmentY = LayoutAlignmentY.Center,
			?style:LayoutStyle, ?styleId:String) {
		if (child == null) throw new Exception("Align requires a child view");
		this.styleId = styleId;
		this.child = child;
		this.style = defaultStyle().overriddenBy(style);
		this.style.childAlignX = alignmentX;
		this.style.childAlignY = alignmentY;
		// Alignment covers the cross axis; center the child on the main axis too
		// so this widget keeps its two-dimensional centering contract for both
		// row and column parents.
		this.style.childDistribution = LayoutDistribution.Center;
	}


	public function build(context:BuildContext):ViewRoot
		return LinearLayout.buildSingleChild(context, SlotKey, Kind, styleId, style, child);

	static function defaultStyle():LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return result;
	}
}

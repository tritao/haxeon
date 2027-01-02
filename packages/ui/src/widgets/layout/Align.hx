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

/** Places a child within its allocated box using NativeUI's axis alignment. */
struct Align implements View implements Equatable {
	/** The style type of its node, "align". */
	public static final Kind = StyleType("align");

	static final SlotKey = Key("align");

	final child:Child;
	final styleId:Null<String>;

	/** The box `child` is placed in. */
	public final style:LayoutStyle;

	/** `child` placed by `alignmentX` and `alignmentY` within the box, centered by default. Throws without a child. */
	public function new(child:View,
			alignmentX:LayoutAlignmentX = LayoutAlignmentX.Center,
			alignmentY:LayoutAlignmentY = LayoutAlignmentY.Center,
			?style:LayoutStyle, ?styleId:String) {
		if (child == null) throw Exception("Align requires a child view");
		this.child = Child(child);
		this.styleId = styleId;
		var merged = defaultStyle();
		merged.assignFrom(style);
		merged.childAlignX = alignmentX;
		merged.childAlignY = alignmentY;
		// Alignment covers the cross axis; center the child on the main axis too
		// so this widget keeps its two-dimensional centering contract for both
		// row and column parents.
		merged.childDistribution = LayoutDistribution.Center;
		this.style = merged;
	}

	public function build(context:BuildContext):ViewRoot
		return LinearLayout.buildSingleChild(context, SlotKey, Kind, styleId, style, child.view);

	static inline function defaultStyle():LayoutStyle {
		return LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
	}
}

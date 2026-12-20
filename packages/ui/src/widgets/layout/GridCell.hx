package haxeon.ui.widgets.layout;

import haxeon.ui.GridItem;
import haxeon.ui.GridItem.GridPlacement;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

/**
 * Places one child in a `Grid` (ADR 0049): a box of its own at `column` and `row`, as wide as its cell and as tall as
 * the child, so the child still aligns by its baseline in its row. For a child whose view takes a `LayoutStyle`, setting
 * its `gridItem` does the same without the box.
 */
struct GridCell implements View implements Equatable {
	/** The style type of its node, "grid-cell". */
	public static final Kind = StyleType("grid-cell");

	static final SlotKey = Key("grid-cell");

	final child:Child;
	final styleId:Null<String>;

	/** The cell's box, with its placement set. */
	public final style:LayoutStyle;

	/** `child` at `column` and `row`, each the next free track by default. */
	public function new(child:View, ?column:GridPlacement, ?row:GridPlacement, ?style:LayoutStyle,
			?styleId:String) {
		if (child == null) throw Exception("A grid cell requires a child view");
		this.child = Child(child);
		this.styleId = styleId;
		var cellStyle = style ?? LayoutStyle {width = LayoutAxis.grow()};
		cellStyle.gridItem = GridItem(column, row);
		this.style = cellStyle;
	}

	public function build(context:BuildContext):ViewRoot
		return LinearLayout.buildSingleChild(context, SlotKey, Kind, styleId, style, child.view);
}

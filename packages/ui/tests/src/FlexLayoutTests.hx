import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.RenderNode;

/** Flow containers: wrapped lines shared across the flow, each solve retained and checked against a solve from scratch. */
class FlexLayoutTests {
	/** A left-to-right wrapping row of `width` by `height` holding five 100 by 40 boxes, ids 10 to 14: two lines. */
	public static function wrappedRow(id:Int, width:Float, height:Float):RenderNode {
		var row = RenderNode.box(id);
		var style = row.style;
		style.width = LayoutAxis.fixed(width);
		style.height = LayoutAxis.fixed(height);
		style.direction = LayoutDirection.LeftToRight;
		style.wrapMode = LayoutWrapMode.Wrap;
		row.style = style;
		for (i in 0...5) row.add(GridLayoutTests.box(10 + i, LayoutAxis.fixed(100),
			LayoutAxis.fixed(i == 1 ? 20 : 40)));
		return row;
	}

	public static function setLines(row:RenderNode, distribution:LayoutDistribution):Void {
		var style = row.style;
		style.lineDistribution = distribution;
		row.style = style;
	}

	public static function y(items:Array<ResolvedLayoutItem>, id:Int):Float
		return GridLayoutTests.item(items, id).y;
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
/** A wrapping row shares the height its lines leave by `lineDistribution`, and a short child aligns inside its line. */
@:test function wrappedLinesShareTheCrossRoom():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var row = FlexLayoutTests.wrappedRow(2, 300, 200);
	var rowStyle = row.style;
	rowStyle.childAlignY = LayoutAlignmentY.Center;
	row.style = rowStyle;
	var root = GridLayoutTests.rooted(1, row);
	// Three boxes fill the first line and two start the second; the lines' 80 leave 120.
	var items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(FlexLayoutTests.y(items, 10), 0, "start: first line");
	GridLayoutTests.near(FlexLayoutTests.y(items, 11), 10, "start: short child centred in its line");
	GridLayoutTests.near(FlexLayoutTests.y(items, 13), 40, "start: second line");
	// A kept row given another distribution moves its lines.
	var expected = [
		{distribution: LayoutDistribution.Center, first: 60.0, second: 100.0},
		{distribution: LayoutDistribution.End, first: 120.0, second: 160.0},
		{distribution: LayoutDistribution.SpaceBetween, first: 0.0, second: 160.0},
		{distribution: LayoutDistribution.SpaceAround, first: 30.0, second: 130.0},
		{distribution: LayoutDistribution.SpaceEvenly, first: 40.0, second: 120.0}
	];
	for (each in expected) {
		FlexLayoutTests.setLines(row, each.distribution);
		items = GridLayoutTests.submit(session, root);
		var label = '${each.distribution}';
		GridLayoutTests.near(FlexLayoutTests.y(items, 10), each.first, '$label: first line');
		GridLayoutTests.near(FlexLayoutTests.y(items, 11), each.first + 10, '$label: short child');
		GridLayoutTests.near(FlexLayoutTests.y(items, 13), each.second, '$label: second line');
	}
	session.dispose();
	fonts.dispose();
}

/** A wrapping column shares its width among its columns; with no room left over the lines stay packed. */
@:test function wrappedColumnsShareTheWidth():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var column = RenderNode.box(2);
	var style = column.style;
	style.width = LayoutAxis.fixed(400);
	style.height = LayoutAxis.fixed(100);
	style.wrapMode = LayoutWrapMode.Wrap;
	style.columnGap = 20;
	style.lineDistribution = LayoutDistribution.End;
	column.style = style;
	for (i in 0...3) column.add(GridLayoutTests.box(10 + i, LayoutAxis.fixed(100), LayoutAxis.fixed(60)));
	var root = GridLayoutTests.rooted(1, column);
	// One box a column: three columns and two gaps take 340 of 400.
	var items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(GridLayoutTests.item(items, 10).x, 60, "first column");
	GridLayoutTests.near(GridLayoutTests.item(items, 12).x, 300, "last column");
	style = column.style;
	style.width = LayoutAxis.fixed(300);
	column.style = style;
	items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(GridLayoutTests.item(items, 10).x, 0, "first column without room");
	GridLayoutTests.near(GridLayoutTests.item(items, 12).x, 240, "last column without room");
	session.dispose();
	fonts.dispose();
}
#end

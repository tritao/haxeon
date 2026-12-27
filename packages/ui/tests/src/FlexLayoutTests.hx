import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.RenderNode;
import std.test.Expect;

/**
 * Flow containers: wrapped lines shared across the flow and growing children's bases, each solve retained and checked
 * against a solve from scratch.
 */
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
		for (i in 0...5) {
			row.add(GridLayoutTests.box(10 + i, LayoutAxis.fixed(100),
				LayoutAxis.fixed(i == 1 ? 20 : 40)));
		}
		return row;
	}

	public static function setLines(row:RenderNode, distribution:LayoutDistribution):Void {
		var style = row.style;
		style.lineDistribution = distribution;
		row.style = style;
	}

	public static function y(items:Array<ResolvedLayoutItem>, id:Int):Float
		return GridLayoutTests.item(items, id).y;

	/** A left-to-right row of `width` holding its children. */
	public static function row(id:Int, width:Float, children:Array<RenderNode>):RenderNode {
		var row = RenderNode.box(id);
		var style = row.style;
		style.width = LayoutAxis.fixed(width);
		style.direction = LayoutDirection.LeftToRight;
		row.style = style;
		for (child in children) row.add(child);
		return row;
	}

	/** A box sized along a row by `width`, holding content `contentWidth` wide. */
	public static function holding(id:Int, width:LayoutAxis, contentWidth:Float):RenderNode {
		var node = GridLayoutTests.box(id, width, LayoutAxis.fit());
		node.add(GridLayoutTests.box(id * 10, LayoutAxis.fixed(contentWidth), LayoutAxis.fixed(20)));
		return node;
	}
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

/** Growing children share the room left after their content; from a basis of zero they share the whole row. */
@:test function growingChildrenStartFromTheirBasis():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var fromContent = FlexLayoutTests.row(2, 600, [
		FlexLayoutTests.holding(3, LayoutAxis.grow(), 50),
		FlexLayoutTests.holding(4, LayoutAxis.grow(), 200)
	]);
	// 350 left after 50 and 200: 175 each.
	var items = GridLayoutTests.submit(session, GridLayoutTests.rooted(1, fromContent));
	GridLayoutTests.near(GridLayoutTests.item(items, 3).width, 225, "from content: narrow");
	GridLayoutTests.near(GridLayoutTests.item(items, 4).width, 375, "from content: wide");
	var fromZero = FlexLayoutTests.row(2, 600, [
		FlexLayoutTests.holding(3, LayoutAxis.grow(0, 0, 1, 0), 50),
		FlexLayoutTests.holding(4, LayoutAxis.grow(0, 0, 1, 0), 200)
	]);
	var root = GridLayoutTests.rooted(1, fromZero);
	items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(GridLayoutTests.item(items, 3).width, 300, "from zero: narrow");
	GridLayoutTests.near(GridLayoutTests.item(items, 4).width, 300, "from zero: wide");
	// A basis never takes a child below its content's minimum.
	var wide = fromZero.children[1].children[0];
	var wideStyle = wide.style;
	wideStyle.width = LayoutAxis.fixed(450);
	wide.style = wideStyle;
	items = GridLayoutTests.submit(session, root);
	Expect.that(GridLayoutTests.item(items, 4).width >= 449.5, "content minimum kept");
	GridLayoutTests.near(GridLayoutTests.item(items, 3).width + GridLayoutTests.item(items, 4).width, 600,
		"row filled");
	session.dispose();
	fonts.dispose();
}

/** A wrapping row breaks its lines at its children's bases, then each line's children grow to fill it. */
@:test function basesBreakWrappedLines():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var gallery = FlexLayoutTests.row(2, 600, [
		for (i in 0...5) GridLayoutTests.box(10 + i, LayoutAxis.grow(0, 0, 1, 140), LayoutAxis.fixed(20))
	]);
	var style = gallery.style;
	style.wrapMode = LayoutWrapMode.Wrap;
	gallery.style = style;
	// Four bases of 140 fit in 600 and grow to 150; the fifth starts a line and takes all of it.
	var items = GridLayoutTests.submit(session, GridLayoutTests.rooted(1, gallery));
	GridLayoutTests.near(GridLayoutTests.item(items, 13).x, 450, "fourth on the first line");
	GridLayoutTests.near(GridLayoutTests.item(items, 13).width, 150, "first line shared");
	GridLayoutTests.near(GridLayoutTests.item(items, 14).y, 20, "fifth on the second line");
	GridLayoutTests.near(GridLayoutTests.item(items, 14).width, 600, "second line taken");
	session.dispose();
	fonts.dispose();
}
#end

/** A basis is a length, scaled with an axis's other lengths; one from content stays so. */
@:test function basesScaleAsLengths():Void {
	Expect.that(LayoutAxis.grow(1, 0, 1, 2).scaledLengths(16).value == 32, "basis scaled");
	Expect.that(LayoutAxis.grow(1).scaledLengths(16).value < 0, "content basis kept");
}

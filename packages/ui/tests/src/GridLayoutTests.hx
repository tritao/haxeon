import haxeon.ui.FontCollection;
import haxeon.ui.GridItem;
import haxeon.ui.GridItem.GridPlacement;
import haxeon.ui.GridTemplate;
import haxeon.ui.GridTemplate.GridTrack;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.TextStyle;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Grid;
import haxeon.ui.widgets.layout.GridCell;
import haxeon.ui.widgets.layout.SizedBox;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;

/** Grid containers (ADR 0049), each solve retained and checked against a solve from scratch. */
class GridLayoutTests {
	public static final Width:Float = 600.0;
	public static final Height:Float = 400.0;

	public static function session(fonts:FontCollection):LayoutSession {
		var session = LayoutSession.create();
		session.setFonts(fonts);
		session.verifyTransactions = true;
		session.verifyLayout = true;
		return session;
	}

	public static function fonts():FontCollection {
		var fonts = FontCollection.create();
		fonts.add(TestFiles.TEXT_FONT);
		return fonts;
	}

	/** A root of the frame's size, top to bottom, holding `child`. */
	public static function rooted(id:Int, child:RenderNode):RenderNode {
		var root = RenderNode.box(id);
		var style = root.style;
		style.width = LayoutAxis.fixed(Width);
		style.height = LayoutAxis.fixed(Height);
		root.style = style;
		root.add(child);
		return root;
	}

	public static function grid(id:Int, template:GridTemplate, width:LayoutAxis, gap:Float = 10.0):RenderNode {
		var node = RenderNode.box(id);
		var style = node.style;
		style.grid = template;
		style.width = width;
		style.columnGap = gap;
		style.rowGap = gap;
		node.style = style;
		return node;
	}

	public static function box(id:Int, width:LayoutAxis, height:LayoutAxis, ?item:GridItem):RenderNode {
		var node = RenderNode.box(id);
		var style = node.style;
		style.width = width;
		style.height = height;
		if (item != null) style.gridItem = item;
		node.style = style;
		return node;
	}

	public static function text(id:Int, value:String, ?item:GridItem):RenderNode {
		var node = RenderNode.textNode(id, value);
		if (item != null) {
			var style = node.style;
			style.gridItem = item;
			node.style = style;
		}
		return node;
	}

	public static function submit(session:LayoutSession, root:RenderNode):Array<ResolvedLayoutItem>
		return session.submit(root, new LayoutFrame(Width, Height), true);

	public static function item(items:Array<ResolvedLayoutItem>, id:Int):ResolvedLayoutItem {
		for (each in items) {
			if (each.id == id) return each;
		}
		throw new Exception('No item $id');
	}

	public static function near(actual:Float, expected:Float, label:String):Void
		Expect.that((actual - expected).abs() < 0.51, '$label: $actual, expected $expected');
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
/** Fixed, fit and fraction columns share the width; an item spanning two columns takes both and their gap. */
@:test function gridTracksShareTheWidth():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var grid = GridLayoutTests.grid(2, GridTemplate.of([
		GridTrack.fixed(50),
		GridTrack.fit(),
		GridTrack.fraction(),
		GridTrack.fraction(2)
	]), LayoutAxis.grow());
	grid.add(GridLayoutTests.box(10, LayoutAxis.grow(), LayoutAxis.fixed(20)));
	grid.add(GridLayoutTests.box(11, LayoutAxis.fixed(40), LayoutAxis.fixed(30)));
	grid.add(GridLayoutTests.box(12, LayoutAxis.grow(), LayoutAxis.fixed(20)));
	grid.add(GridLayoutTests.box(13, LayoutAxis.grow(), LayoutAxis.fixed(20)));
	grid.add(GridLayoutTests.box(14, LayoutAxis.grow(), LayoutAxis.fixed(10), GridItem.spanning(2)));
	grid.add(GridLayoutTests.box(15, LayoutAxis.grow(), LayoutAxis.grow()));
	var root = GridLayoutTests.rooted(1, grid);
	var items = GridLayoutTests.submit(session, root);
	// 600 less three gaps, 50 and 40 leaves 480 for the fractions: 160 and 320.
	GridLayoutTests.near(GridLayoutTests.item(items, 10).width, 50, "fixed column");
	GridLayoutTests.near(GridLayoutTests.item(items, 11).x, 60, "fit column");
	GridLayoutTests.near(GridLayoutTests.item(items, 12).x, 110, "first fraction");
	GridLayoutTests.near(GridLayoutTests.item(items, 12).width, 160, "first fraction's width");
	GridLayoutTests.near(GridLayoutTests.item(items, 13).x, 280, "second fraction");
	GridLayoutTests.near(GridLayoutTests.item(items, 13).width, 320, "second fraction's width");
	// The first row is its tallest item's 30; the spanning item starts the next row.
	GridLayoutTests.near(GridLayoutTests.item(items, 14).y, 40, "second row");
	GridLayoutTests.near(GridLayoutTests.item(items, 14).width, 100, "spanning item");
	GridLayoutTests.near(GridLayoutTests.item(items, 15).x, 110, "item after a span");
	GridLayoutTests.near(GridLayoutTests.item(items, 15).height, 10, "item filling its row");
	// A kept grid given a new width shares the fractions again.
	var gridStyle = grid.style;
	gridStyle.width = LayoutAxis.fixed(450);
	grid.style = gridStyle;
	items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(GridLayoutTests.item(items, 13).width, 220, "second fraction after a resize");
	session.dispose();
	fonts.dispose();
}

/** A fraction grid sized to its content shares exactly enough for each column's content, so nothing is cut. */
@:test function fractionGridFitsItsContent():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var grid = GridLayoutTests.grid(2, GridTemplate.of([GridTrack.fraction(), GridTrack.fraction()]), LayoutAxis.fit());
	grid.add(GridLayoutTests.box(10, LayoutAxis.fixed(100), LayoutAxis.fixed(20)));
	grid.add(GridLayoutTests.box(11, LayoutAxis.fixed(250), LayoutAxis.fixed(20)));
	var items = GridLayoutTests.submit(session, GridLayoutTests.rooted(1, grid));
	GridLayoutTests.near(GridLayoutTests.item(items, 2).width, 510, "grid width");
	GridLayoutTests.near(GridLayoutTests.item(items, 11).x, 260, "second column");
	session.dispose();
	fonts.dispose();
}

/**
 * Under width pressure a form's field column keeps its minimum and the label column gives way, its text wrapping; as
 * the label grows, the other column's cells are laid out again.
 */
@:test function formLabelsGiveWay():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var grid = GridLayoutTests.grid(2, GridTemplate.of([GridTrack.fit(), GridTrack.fraction(1, 120)]),
		LayoutAxis.fixed(200));
	var label = GridLayoutTests.text(10, "A label long enough to wrap");
	grid.add(label);
	grid.add(GridLayoutTests.box(11, LayoutAxis.grow(), LayoutAxis.fixed(20)));
	grid.add(GridLayoutTests.text(12, "Short"));
	grid.add(GridLayoutTests.box(13, LayoutAxis.grow(), LayoutAxis.fixed(20)));
	var root = GridLayoutTests.rooted(1, grid);
	var items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(GridLayoutTests.item(items, 11).width, 120, "field at its minimum");
	GridLayoutTests.near(GridLayoutTests.item(items, 10).width, 70, "label column");
	Expect.that(GridLayoutTests.item(items, 10).height > 30, "the label wraps");
	Expect.that(GridLayoutTests.item(items, 12).y >= GridLayoutTests.item(items, 10).height + 10,
		"rows do not overlap");
	var gridStyle = grid.style;
	gridStyle.width = LayoutAxis.fixed(500);
	grid.style = gridStyle;
	items = GridLayoutTests.submit(session, root);
	var wide = GridLayoutTests.item(items, 10).width;
	GridLayoutTests.near(GridLayoutTests.item(items, 11).x, wide + 10, "field after the label's fit");
	label.text = "A";
	items = GridLayoutTests.submit(session, root);
	Expect.that(GridLayoutTests.item(items, 11).x < wide, "the label column narrows with its text");
	GridLayoutTests.near(GridLayoutTests.item(items, 13).x, GridLayoutTests.item(items, 11).x, "fields share a column");
	session.dispose();
	fonts.dispose();
}

/** Explicit cells, overlapping ones, starts past the last column, and row or column locked items. */
@:test function gridItemsAreWhereTheySay():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var grid = GridLayoutTests.grid(2, GridTemplate.of([
		GridTrack.fixed(100),
		GridTrack.fixed(100),
		GridTrack.fixed(100)
	]), LayoutAxis.fit());
	var size = LayoutAxis.fixed(10);
	grid.add(GridLayoutTests.box(10, size, size, GridItem.at(1, 1)));
	grid.add(GridLayoutTests.box(11, size, size, GridItem.at(1, 1)));
	grid.add(GridLayoutTests.box(12, size, size, GridItem.at(7, 0)));
	grid.add(GridLayoutTests.box(13, size, size));
	grid.add(GridLayoutTests.box(14, size, size, GridItem(null, GridPlacement.at(1))));
	grid.add(GridLayoutTests.box(15, size, size, GridItem(GridPlacement.at(1), null)));
	grid.add(GridLayoutTests.box(16, size, size, GridItem(GridPlacement.auto(5), null)));
	var root = GridLayoutTests.rooted(1, grid);
	var items = GridLayoutTests.submit(session, root);
	inline function at(id:Int, x:Float, y:Float):Void {
		GridLayoutTests.near(GridLayoutTests.item(items, id).x, x, '$id x');
		GridLayoutTests.near(GridLayoutTests.item(items, id).y, y, '$id y');
	}
	at(10, 110, 20);
	at(11, 110, 20);
	at(12, 220, 0);
	// Locked to row 1: its first free cell there; then the rest flow from the first cell.
	at(14, 0, 20);
	at(13, 0, 0);
	// Locked to column 1: at or after the cursor, in the first row free there.
	at(15, 110, 0);
	// Five columns cut to three take a row of their own.
	at(16, 0, 40);
	// Only a child's placement changing places it again.
	var moved = grid.children[3];
	var movedStyle = moved.style;
	movedStyle.gridItem = GridItem.at(2, 3);
	moved.style = movedStyle;
	items = GridLayoutTests.submit(session, root);
	at(13, 220, 60);
	// Inserting and removing children shifts the items placed after them.
	grid.insertChild(0, GridLayoutTests.box(17, size, size));
	items = GridLayoutTests.submit(session, root);
	at(17, 0, 0);
	at(16, 0, 40);
	grid.remove(grid.children[0]);
	items = GridLayoutTests.submit(session, root);
	at(15, 110, 0);
	session.dispose();
	fonts.dispose();
}

/** Items align in their cells; a row's baseline-aligned items share its baseline, and the grid takes its first row's. */
@:test function gridItemsAlignInTheirCells():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var grid = GridLayoutTests.grid(2, GridTemplate.of([GridTrack.fixed(200), GridTrack.fixed(200)]), LayoutAxis.fit());
	var gridStyle = grid.style;
	gridStyle.childAlignY = LayoutAlignmentY.Baseline;
	grid.style = gridStyle;
	var small = GridLayoutTests.text(10, "small");
	var large = RenderNode.textNode(11, "Large");
	large.textStyle = new TextStyle(32);
	var centered = GridLayoutTests.box(12, LayoutAxis.fixed(20), LayoutAxis.fixed(20));
	var centeredStyle = centered.style;
	centeredStyle.alignSelfX = LayoutSelfAlignment.Center;
	centeredStyle.alignSelfY = LayoutSelfAlignment.End;
	centered.style = centeredStyle;
	var tall = GridLayoutTests.box(13, LayoutAxis.fixed(20), LayoutAxis.fixed(60));
	grid.add(small);
	grid.add(large);
	grid.add(centered);
	grid.add(tall);
	// A row aligning by baselines aligns the grid by its first row's.
	var line = RenderNode.box(3);
	var lineStyle = line.style;
	lineStyle.direction = LayoutDirection.LeftToRight;
	lineStyle.childAlignY = LayoutAlignmentY.Baseline;
	line.style = lineStyle;
	line.add(GridLayoutTests.text(4, "beside"));
	line.add(grid);
	var root = GridLayoutTests.rooted(1, line);
	var items = GridLayoutTests.submit(session, root);
	var smallItem = GridLayoutTests.item(items, 10), largeItem = GridLayoutTests.item(items, 11);
	// Published baselines are in layout coordinates.
	GridLayoutTests.near(smallItem.baseline, largeItem.baseline, "shared baseline");
	Expect.that(smallItem.y > largeItem.y, "the smaller text moves down to the baseline");
	GridLayoutTests.near(GridLayoutTests.item(items, 4).baseline, largeItem.baseline, "the grid's baseline");
	GridLayoutTests.near(GridLayoutTests.item(items, 12).x - GridLayoutTests.item(items, 2).x, 90,
		"centred across its cell");
	GridLayoutTests.near(GridLayoutTests.item(items, 12).y, GridLayoutTests.item(items, 13).y + 40,
		"at its cell's end");
	session.dispose();
	fonts.dispose();
}

/** A fraction row keeps the height its wrapped text needs; an absolute child is placed as in flow; a clipping grid keeps its fits. */
@:test function gridRowsHoldTheirContent():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var grid = GridLayoutTests.grid(2, GridTemplate.of([GridTrack.fixed(60)], [GridTrack.fraction()]),
		LayoutAxis.fit());
	var gridStyle = grid.style;
	gridStyle.height = LayoutAxis.fixed(12);
	grid.style = gridStyle;
	grid.add(GridLayoutTests.text(10, "words that wrap in a narrow column"));
	grid.add(GridLayoutTests.text(11, "next"));
	var placed = GridLayoutTests.box(12, LayoutAxis.fixed(5), LayoutAxis.fixed(5));
	var placedStyle = placed.style;
	placedStyle.positioning = LayoutPositioning.Absolute;
	placedStyle.positionX = 33;
	placedStyle.positionY = 44;
	placed.style = placedStyle;
	grid.add(placed);
	var root = GridLayoutTests.rooted(1, grid);
	var items = GridLayoutTests.submit(session, root);
	var first = GridLayoutTests.item(items, 10);
	Expect.that(first.height > 30, "the text wraps");
	Expect.that(GridLayoutTests.item(items, 11).y >= first.y + first.height, "the next row starts below the text");
	GridLayoutTests.near(GridLayoutTests.item(items, 12).x - GridLayoutTests.item(items, 2).x, 33, "absolute child");
	var clipping = GridLayoutTests.grid(3, GridTemplate.of([GridTrack.fit(), GridTrack.fit()]), LayoutAxis.fixed(100));
	var clippingStyle = clipping.style;
	clippingStyle.clipHorizontal = true;
	clipping.style = clippingStyle;
	clipping.add(GridLayoutTests.box(20, LayoutAxis.fixed(80), LayoutAxis.fixed(10)));
	clipping.add(GridLayoutTests.box(21, LayoutAxis.fixed(80), LayoutAxis.fixed(10)));
	root.add(clipping);
	items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(GridLayoutTests.item(items, 21).x - GridLayoutTests.item(items, 3).x, 90,
		"a clipping grid scrolls");
	session.dispose();
	fonts.dispose();
}

/** A spanning item wider than its columns widens their fit tracks, and narrowing it narrows them again. */
@:test function spanningItemsWidenFitTracks():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var grid = GridLayoutTests.grid(2, GridTemplate.of([GridTrack.fit(), GridTrack.fit(), GridTrack.fixed(30)]),
		LayoutAxis.fit());
	grid.add(GridLayoutTests.box(10, LayoutAxis.fixed(40), LayoutAxis.fixed(10)));
	grid.add(GridLayoutTests.box(11, LayoutAxis.fixed(20), LayoutAxis.fixed(10)));
	var wide = GridLayoutTests.box(12, LayoutAxis.fixed(170), LayoutAxis.fixed(10), GridItem.at(0, 1, 2));
	grid.add(wide);
	var root = GridLayoutTests.rooted(1, grid);
	var items = GridLayoutTests.submit(session, root);
	// 170 less the gap is 100 more than 40 and 20: 50 to each.
	GridLayoutTests.near(GridLayoutTests.item(items, 11).x, 100, "widened first column");
	GridLayoutTests.near(GridLayoutTests.item(items, 2).width, 210, "grid width");
	var wideStyle = wide.style;
	wideStyle.width = LayoutAxis.fixed(30);
	wide.style = wideStyle;
	items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(GridLayoutTests.item(items, 11).x, 50, "first column back to its item");
	session.dispose();
	fonts.dispose();
}

/** A fill grid fits as many columns as its width holds, exactly at the boundary too, and reflows as it changes. */
@:test function fillColumnsFollowTheWidth():Void {
	var fonts = GridLayoutTests.fonts(), session = GridLayoutTests.session(fonts);
	var grid = GridLayoutTests.grid(2, GridTemplate.fill(100), LayoutAxis.fixed(320));
	for (k in 0...5) grid.add(GridLayoutTests.box(10 + k, LayoutAxis.grow(), LayoutAxis.fixed(20)));
	grid.add(GridLayoutTests.box(20, LayoutAxis.grow(), LayoutAxis.fixed(20), GridItem.at(9, 3)));
	var root = GridLayoutTests.rooted(1, grid);
	var items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(GridLayoutTests.item(items, 12).x, 220, "three columns at the boundary");
	GridLayoutTests.near(GridLayoutTests.item(items, 13).y, 30, "the fourth item wraps");
	GridLayoutTests.near(GridLayoutTests.item(items, 20).x, 220, "a start past the count moves back");
	function width(value:Float):Void {
		var style = grid.style;
		style.width = LayoutAxis.fixed(value);
		grid.style = style;
		items = GridLayoutTests.submit(session, root);
	}
	width(319);
	GridLayoutTests.near(GridLayoutTests.item(items, 11).width, 154.5, "two columns share the width");
	GridLayoutTests.near(GridLayoutTests.item(items, 12).y, 30, "the third item wraps");
	width(310);
	GridLayoutTests.near(GridLayoutTests.item(items, 11).width, 150, "the same count, wider columns");
	width(560);
	GridLayoutTests.near(GridLayoutTests.item(items, 14).x, 456, "five columns");
	// Sized to its content, it shows its items in one row.
	var gridStyle = grid.style;
	gridStyle.width = LayoutAxis.fit();
	grid.style = gridStyle;
	grid.remove(grid.children[5]);
	items = GridLayoutTests.submit(session, root);
	GridLayoutTests.near(GridLayoutTests.item(items, 2).width, 540, "five columns in a fit grid");
	session.dispose();
	fonts.dispose();
}

/** `Grid` lays its children out in its template; `GridCell` places one that takes no style, as wide as its cell. */
@:test function gridViewsPlaceTheirChildren():Void {
	var fonts = GridLayoutTests.fonts();
	defer fonts.dispose();
	var ui = UiContext(LayoutSession.create(), fonts);
	var view = Grid([
		Keyed("first", SizedBox(Text("first"), LayoutAxis.fixed(40), LayoutAxis.fixed(20))),
		Keyed("placed", GridCell(Text("placed"), GridPlacement.at(2), GridPlacement.at(1)))
	], GridTemplate.of([
		GridTrack.fixed(50),
		GridTrack.fixed(60),
		GridTrack.fixed(70)
	]),
		LayoutStyle {columnGap = 10.0, rowGap = 10.0});
	function build():View return view;
	ui.submit(KeyedRoot("grid", build), LayoutFrame(400, 300));
	var root = ui.root;
	if (root == null) return Expect.fail("no root");
	var found:Null<RenderNode> = null;
	root.walk(node -> if (node.text == "placed") found = node);
	var placed = found?.parent;
	if (placed == null) return Expect.fail("no cell");
	var grid = root.children[0], bounds = placed.globalBounds(), origin = grid.globalBounds();
	GridLayoutTests.near(bounds.x - origin.x, 130, "third column");
	GridLayoutTests.near(bounds.y - origin.y, 30, "second row");
	GridLayoutTests.near(bounds.width, 70, "as wide as its cell");
}
#end

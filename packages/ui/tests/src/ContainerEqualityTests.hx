import haxeon.ui.LayoutAxis;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.collections.VirtualGrid;
import haxeon.ui.widgets.collections.VirtualList;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;

/** A view with no value equality: equal only to itself. */
class PlainView implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot
		return Spacer(LayoutAxis.fixed(1.0), LayoutAxis.fixed(1.0)).build(context);
}

/**
 * Containers compare by their field types: children element by element under their keys, a class view by identity, a
 * scroll view's controller by instance and its callbacks not at all, a tracked scope by its body function.
 */
@:test function containersCompareByFieldTypes():Void {
	inline function column(label:String):Column
		return Column([Keyed("title", Text(label)), Keyed("gap", Spacer(LayoutAxis.grow(), LayoutAxis.fixed(4.0)))]);
	if (column("Files") != column("Files")) return Expect.fail("a column of equal children differs");
	if (column("Files") == column("Edit")) return Expect.fail("a column with a new label is equal");
	if (Row([Keyed("a", Text("x"))]) == Row([Keyed("b", Text("x"))])) return Expect.fail("a new key is equal");

	var plain = new PlainView();
	if (Keyed("view", plain) != Keyed("view", plain)) return Expect.fail("the same class view differs");
	if (Keyed("view", plain) == Keyed("view", new PlainView())) return Expect.fail("a new class view is equal");

	var controller = ScrollController();
	inline function scroll(controller:ScrollController):ScrollView
		return ScrollView(column("Files"), controller:, onScroll: _ -> {});
	if (scroll(controller) != scroll(controller)) return Expect.fail("a scroll view with a new callback differs");
	if (scroll(controller) == scroll(ScrollController())) return Expect.fail("a new controller is equal");

	var body = () -> (Text("tracked"):View);
	if (TrackedScope("scope", body) != TrackedScope("scope", body)) return Expect.fail("the same body differs");
	if (TrackedScope("scope", body) == TrackedScope("scope", () -> (Text("tracked"):View)))
		Expect.fail("a new body function is equal");
}

/**
 * A virtual collection described again with the same builders is equal, its default virtualization policy a value; a
 * new builder function is a new description.
 */
@:test function virtualCollectionsCompareByBuilders():Void {
	var item = (index:Int) -> (Text('item $index'):View);
	if (VirtualList(10, 20.0, item) != VirtualList(10, 20.0, item)) return Expect.fail("the same list differs");
	if (VirtualList(10, 20.0, item) == VirtualList(10, 20.0, index -> Text('item $index')))
		return Expect.fail("a new item builder is equal");
	var cell = (row:Int, column:Int) -> (Text('$row,$column'):View);
	if (VirtualGrid(4, 3, 20.0, 40.0, cell, onCellActivate: (_, _) -> {})
		!= VirtualGrid(4, 3, 20.0, 40.0, cell, onCellActivate: (_, _) -> {})) {
		Expect.fail("a grid with a new callback differs");
	}
}

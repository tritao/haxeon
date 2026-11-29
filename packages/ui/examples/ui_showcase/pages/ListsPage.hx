package pages;

import UiExplorer;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderScope.ScopeView;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;

/** Model-backed virtualized scrolling and visible-range reporting. */
class ListsPage {
	public static function createListView(explorer:UiExplorer):ListView {
		var listStyle = new LayoutStyle();
		listStyle.width = LayoutAxis.grow();
		listStyle.height = LayoutAxis.fixed(350.0);
		listStyle.clipVertical = true;
		return new ListView("ten-thousand-rows", new ShowcaseListModel(explorer),
			listStyle, explorer.state.listController, 350.0);
	}

	public static function build(explorer:UiExplorer, items:Array<KeyedView>):Void {
		explorer.pageHeading(items, "Scrolling & Data",
			"A model-backed ListView with a real 10,000-item data set, stable keys, semantics, and explicit visible-range reporting.");
		items.push(explorer.keyed("list-status", explorer.panel("list-status",
			[explorer.keyed("status", new ListRangeStatus(explorer)),
			explorer.keyed("copy",
			explorer.caption("Scroll inside the list. ListView materializes only the viewport window and a small overscan as Haxe widgets.")),
			explorer.keyed("jump", explorer.button("Jump to row 415", "jump-row", () -> {
				explorer.listView.scrollTo(414);
			}))])));
		items.push(explorer.keyed("list-view", explorer.listView));
		var fillerRows = explorer.state.scrollMeasureFillerRows;
		if (fillerRows > 0) items.push(explorer.keyed("measure-filler", filler(fillerRows)));
	}

	/** `rows` rows of five labels each: content that stays still while the list scrolls. */
	static function filler(rows:Int):View {
		var lines:Array<KeyedView> = [];
		for (row in 0...rows) {
			var cells:Array<KeyedView> = [
				for (cell in 0...5) new KeyedView('cell-$cell', new Text('Item ${row * 5 + cell}'))
			];
			lines.push(new KeyedView('row-$row', new Row('filler-row-$row', cells)));
		}
		return new Column("measure-filler", lines);
	}
}

private class ShowcaseListModel implements ListViewModel {
	final explorer:UiExplorer;

	public function new(explorer:UiExplorer) {
		this.explorer = explorer;
	}

	public function count():Int
		return UiExplorer.LIST_COUNT;

	public function keyAt(index:Int):String
		return 'row-$index';

	public function estimatedExtent():Float
		return UiExplorer.LIST_ROW_HEIGHT;

	public function extentIsUniform():Bool
		return true;

	public function extentAt(index:Int):Float
		return UiExplorer.LIST_ROW_HEIGHT;

	public function totalExtent():Null<Float>
		return UiExplorer.LIST_COUNT * UiExplorer.LIST_ROW_HEIGHT;

	public function buildItem(index:Int):View {
		var rowStyle = new LayoutStyle();
		rowStyle.width = LayoutAxis.grow();
		rowStyle.height = LayoutAxis.fixed(UiExplorer.LIST_ROW_HEIGHT);
		rowStyle.padding = new Insets(8.0, 7.0, 8.0, 7.0);
		rowStyle.background = explorer.state.lightTheme
			? (index % 2 == 0 ? UiExplorer.color(0.98, 0.99, 1.0)
			: UiExplorer.color(0.91, 0.94, 0.98))
			: (index % 2 == 0 ? UiExplorer.color(0.11, 0.14, 0.20)
			: UiExplorer.color(0.13, 0.16, 0.23));
		return new Text('ROW ${index + 1}  ·  virtual item', rowStyle);
	}

	public function revision():Int
		return explorer.state.lightTheme ? 1 : 2;
}

/** The rows the list shows, in a scope of its own: it reads the scroll offset, so scrolling reruns only it. */
private class ListRangeStatus implements ScopeView {
	final explorer:UiExplorer;

	public function new(explorer:UiExplorer) {
		this.explorer = explorer;
	}

	public function scopeKey():String
		return "list-range-status";

	public function inputsEqual(previous:ScopeView):Bool
		return Std.isOfType(previous, ListRangeStatus) && (cast previous:ListRangeStatus).explorer == explorer;

	public function buildBody(context:BuildContext):ViewRoot {
		var controller = explorer.state.listController;
		var first = Std.int(controller.offsetY / UiExplorer.LIST_ROW_HEIGHT) + 1;
		var last = Std.int((controller.offsetY + Math.max(0.0, controller.viewportHeight)) / UiExplorer.LIST_ROW_HEIGHT)
			+ 1;
		if (last > UiExplorer.LIST_COUNT)
			last = UiExplorer.LIST_COUNT;
		if (first > UiExplorer.LIST_COUNT)
			first = UiExplorer.LIST_COUNT;
		return new Text('Rendering rows ${first}–${last} / ${UiExplorer.LIST_COUNT}', null,
			context.theme.tokens.success).build(context);
	}

	public function build(context:BuildContext):ViewRoot
		return context.mountComponent(this);
}

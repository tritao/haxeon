package pages;

import UiExplorer;
import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.collections.TableView;
import haxeon.ui.widgets.collections.TreeView;
import haxeon.ui.widgets.collections.VirtualGrid;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Padding;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;

/** Model-backed virtualized collections: ListView, TableView, TreeView, and VirtualGrid. */
class ListsPage {
	static final state:ListsDemoState = ListsDemoState();

	public static function createListView(explorer:UiExplorer):ListView {
		var listStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(UiExplorer.LIST_HEIGHT),
			clipVertical = true
		};
		return ListView(ShowcaseListModel(explorer, state),
			listStyle, explorer.state.listScroll, UiExplorer.LIST_HEIGHT,
			selectedIndex: state.selectedListRow,
			onSelectionChanged: index -> {
				state.selectedListRow = index;
			},
				listController: explorer.state.listController);
	}

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Data & Collections",
			"Virtualized model-backed collections: 10,000-row ListView, sortable TableView, hierarchical TreeView, and 2D VirtualGrid.");

		var fillerRows = explorer.state.scrollMeasureFillerRows;
		if (fillerRows > 0) {
			appendListViewSection(explorer, items);
			items.push(explorer.keyed("measure-filler", filler(fillerRows)));
			return;
		}

		items.push(explorer.keyed("collections-tabs", explorer.panel("collections-tabs", [explorer.keyed("tabs", Tabs([
			TabItem("list", "ListView (10k)",
				Padding(buildListTab(explorer), Insets(0.0, 12.0, 0.0, 0.0))),
			TabItem("table", "TableView",
				Padding(buildTableTab(explorer), Insets(0.0, 12.0, 0.0, 0.0))),
			TabItem("tree", "TreeView",
				Padding(buildTreeTab(explorer), Insets(0.0, 12.0, 0.0, 0.0))),
			TabItem("grid", "VirtualGrid",
				Padding(buildGridTab(explorer), Insets(0.0, 12.0, 0.0, 0.0)))
		], state.activeTab, value -> {
			state.activeTab = value;
		}))])));
	}

	static function appendListViewSection(explorer:UiExplorer, items:Array<Keyed>):Void {
		items.push(explorer.keyed("list-status", explorer.panel("list-status", [
			explorer.keyed("status", ListRangeStatus(explorer)),
			explorer.keyed("copy",
				explorer.caption("Scroll inside the list. ListView materializes only the viewport window and a small overscan as Haxeon widgets.")),
			explorer.keyed("jump", explorer.button("Jump to row 415", "jump-row",
				() -> explorer.state.listController.scrollTo(414)))
		])));
		var list = explorer.listView;
		if (list != null)
			items.push(explorer.keyed("list-view", list));
	}

	static function buildListTab(explorer:UiExplorer):View {
		var selectedLabel = state.selectedListRow >= 0
			? 'Selected: ROW ${state.selectedListRow + 1} · Worker shard ${state.selectedListRow % 64}'
			: "Click any row or use arrow keys to select an item";
		var children:Array<Keyed> = [
			explorer.keyed("status-row", Row([
				explorer.keyed("range", ListRangeStatus(explorer)),
				explorer.keyed("selected", explorer.caption(selectedLabel))
			], explorer.rowStyle(16.0))),
			explorer.keyed("copy",
				explorer.caption("Scroll inside the list. ListView materializes only the viewport window and a small overscan as Haxeon widgets.")),
			explorer.keyed("actions", Row([
				explorer.keyed("jump", explorer.button("Jump to row 415", "jump-row",
					() -> explorer.state.listController.scrollTo(414))),
				explorer.keyed("jump-top", explorer.button("Back to top", "jump-top",
					() -> explorer.state.listController.scrollTo(0)))
			], explorer.rowStyle(10.0)))
		];
		var list = explorer.listView;
		if (list != null)
			children.push(explorer.keyed("list-view", list));
		return Column(children, LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fit(), childGap = 10.0});
	}

	static function buildTableTab(explorer:UiExplorer):View {
		var _ = state.tableSortRevision;
		var sorted = state.sortedPackages();
		var selectedInfo = state.tableSelectedRow >= 0 && state.tableSelectedRow < sorted.length
			? 'Selected: ${sorted[state.tableSelectedRow].name} (${sorted[state.tableSelectedRow].category}, ${sorted[state.tableSelectedRow].modules} modules)'
			: "Click a column header to sort or a row to select.";
		var sortInfo = state.tableSortColumn >= 0 && state.tableSortColumn < state.tableColumns.length
			? 'Sorted by ${state.tableColumns[state.tableSortColumn].label} (${state.tableSortAscending ? "asc" : "desc"})'
			: "Unsorted";

		var tokens = explorer.context.buildContext.theme.tokens;
		var viewportStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(340.0),
			background = tokens.surface,
			radius = CornerRadii.all(7.0)
		};

		var table = TableView(sorted.length, state.tableColumns, 36.0, (row, column) -> {
			var entry = sorted[row];
			var textValue = switch column.key {
				case "name": entry.name;
				case "category": entry.category;
				case "status": entry.status;
				case "modules": '${entry.modules}';
				case "buildMs": '${entry.buildMs} ms';
				default: "";
			};
			var color:Null<Color> = column.key == "status"
				? statusColor(entry.status, explorer.state.lightTheme)
				: (column.key == "category" ? tokens.textSecondary : null);
			var cellStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				padding = Insets(10.0, 8.0, 10.0, 8.0),
				background = row % 2 == 0
					? Color.rgba(0.0, 0.0, 0.0, 0.0)
					: (explorer.state.lightTheme
					? UiExplorer.color(0.96, 0.97, 0.99) : UiExplorer.color(0.10, 0.13, 0.19))
			};
			var overrideStyle = column.key == "name"
				? TextStyleOverride.text(Length.rem(0.8125), fontWeight: haxeon.ui.TextStyle.FontWeight.Medium)
				: TextStyleOverride.text(Length.rem(0.8125));
			return Text(textValue, cellStyle, color, overrideStyle);
		}, viewportStyle, row -> sorted[row].name, null, 720.0, 340.0, 36.0,
			state.tableSelectedRow, row -> {
			state.tableSelectedRow = row;
		}, state.tableSelectedColumn, (row, column) -> {
			state.tableSelectedRow = row;
			state.tableSelectedColumn = column;
		}, state.tableSortColumn, state.tableSortAscending, (column, ascending) -> {
			state.tableSortColumn = column;
			state.tableSortAscending = ascending;
			state.tableSortRevision++;
		});

		var tableFrame = Column([explorer.keyed("table-view", table)], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(1.0, 1.0, 1.0, 1.0),
			background = tokens.border,
			radius = CornerRadii.all(8.0)
		});
		return Column([
			explorer.keyed("meta", Row([
				explorer.keyed("selected", explorer.caption(selectedInfo)),
				explorer.keyed("sort", explorer.caption(sortInfo))
			], explorer.rowStyle(16.0))),
			explorer.keyed("table-frame", tableFrame)
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			childGap = 10.0
		});
	}

	static function buildTreeTab(explorer:UiExplorer):View {
		var model = ProjectTreeModel(explorer);
		var viewportStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(330.0),
			background = explorer.state.lightTheme
				? UiExplorer.color(0.95, 0.97, 1.0) : UiExplorer.color(0.08, 0.11, 0.17),
			radius = CornerRadii.all(6.0)
		};
		var tree = TreeView(model, viewportStyle, null, 330.0,
			selectedKey: state.treeSelectedKey,
			expandedKeys: ["packages", "packages/ui", "packages/ui/widgets"],
			onSelectionChanged: key -> {
				state.treeSelectedKey = key;
			},
				onItemActivated: key -> {
			state.treeLastActivated = key;
		},
			onExpandedChanged: (key, expanded) -> {
			state.treeLastExpanded = '$key (${expanded ? "expanded" : "collapsed"})';
		},
			expandOnSingleClick: true,
			verticalGuidesOnly: true);

		return Column([
			explorer.keyed("meta",
				explorer.caption('Selected: ${state.treeSelectedKey} · Last toggle: ${state.treeLastExpanded} · Last open: ${state.treeLastActivated}')),
			explorer.keyed("tree-view", tree)
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			childGap = 10.0
		});
	}

	static function buildGridTab(explorer:UiExplorer):View {
		var rows = 25;
		var cols = 4;
		var selectedIndex = state.gridSelectedRow * cols + state.gridSelectedCol + 1;
		var viewportStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(330.0),
			background = explorer.state.lightTheme
				? UiExplorer.color(0.95, 0.97, 1.0) : UiExplorer.color(0.08, 0.11, 0.17),
			radius = CornerRadii.all(6.0)
		};

		var grid = VirtualGrid(rows, cols, 96.0, 176.0, (row, col) -> {
			var idx = row * cols + col;
			var isSelected = state.gridSelectedRow == row && state.gridSelectedCol == col;
			var accent = tileAccent(idx);
			var cardBg = isSelected
				? (explorer.state.lightTheme
				? UiExplorer.color(0.86, 0.91, 1.0) : UiExplorer.color(0.16, 0.24, 0.38))
				: (explorer.state.lightTheme
				? UiExplorer.color(0.97, 0.98, 1.0) : UiExplorer.color(0.11, 0.14, 0.21));
			var cardStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				padding = Insets(10.0, 8.0, 10.0, 8.0),
				childGap = 6.0,
				background = cardBg,
				radius = CornerRadii.all(6.0)
			};
			var swatchStyle = LayoutStyle {
				width = LayoutAxis.fixed(10.0),
				height = LayoutAxis.fixed(10.0),
				background = accent,
				radius = CornerRadii.all(5.0)
			};
			var categories = ["Shader", "Widget", "Layout", "Canvas", "Audio", "Asset"];
			var category = categories[idx % categories.length];
			var tile = Column([
				Keyed("head", Row([
					Keyed("dot", Padding(Text(""), Insets(0.0, 0.0, 0.0, 0.0), swatchStyle)),
					Keyed("title", Text('Tile #${idx + 1}', null, null, TextStyleOverride.text(Length.rem(0.8125))))
				], LayoutStyle {
					width = LayoutAxis.grow(),
					direction = LayoutDirection.LeftToRight,
					childGap = 6.0,
					childAlignY = LayoutAlignmentY.Center
				})),
				Keyed("tag", explorer.caption('$category · R${row + 1} C${col + 1}')),
				Keyed("state", explorer.caption(isSelected ? "Selected" : "Click to select"))
			], cardStyle);
			return Padding(tile, Insets(6.0, 6.0, 6.0, 6.0));
		}, viewportStyle, (row, col) -> 'tile-$row-$col', null, 720.0, 330.0,
			(row, col) -> {
			state.gridSelectedRow = row;
			state.gridSelectedCol = col;
		},
			(row, col) -> state.gridSelectedRow == row && state.gridSelectedCol == col);

		return Column([
			explorer.keyed("meta",
				explorer.caption('100 virtualized tiles (25 × 4) · Active tile: #$selectedIndex (Row ${state.gridSelectedRow + 1}, Col ${state.gridSelectedCol + 1})')),
			explorer.keyed("grid-view", grid)
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			childGap = 10.0
		});
	}

	static function statusColor(status:String, lightTheme:Bool):Color {
		return switch status {
			case "Stable": lightTheme ? UiExplorer.color(0.08, 0.52, 0.28) : UiExplorer.color(0.36, 0.84, 0.56);
			case "Beta": lightTheme ? UiExplorer.color(0.14, 0.40, 0.78) : UiExplorer.color(0.46, 0.72, 1.0);
			case "Tuning": lightTheme ? UiExplorer.color(0.72, 0.44, 0.04) : UiExplorer.color(0.96, 0.72, 0.30);
			default: lightTheme ? UiExplorer.color(0.42, 0.46, 0.54) : UiExplorer.color(0.68, 0.72, 0.80);
		};
	}

	static function tileAccent(index:Int):Color {
		return switch (index % 6) {
			case 0: UiExplorer.color(0.22, 0.52, 0.94);
			case 1: UiExplorer.color(0.14, 0.68, 0.48);
			case 2: UiExplorer.color(0.86, 0.54, 0.14);
			case 3: UiExplorer.color(0.64, 0.36, 0.88);
			case 4: UiExplorer.color(0.84, 0.28, 0.42);
			default: UiExplorer.color(0.16, 0.62, 0.76);
		};
	}

	/** `rows` rows of five labels each: content that stays still while the list scrolls. */
	static function filler(rows:Int):View {
		var lines:Array<Keyed> = [];
		for (row in 0...rows) {
			var cells:Array<Keyed> = [
				for (cell in 0...5) Keyed('cell-$cell', Text('Item ${row * 5 + cell}'))
			];
			lines.push(Keyed('row-$row', Row(cells)));
		}
		return Column(lines);
	}
}

private typedef PackageRow = {
	name:String,
	category:String,
	status:String,
	modules:Int,
	buildMs:Int
};

private class ListsDemoState implements Observable {
	public var activeTab:String = "list";
	public var selectedListRow:Int = 0;

	public var tableSelectedRow:Int = 0;
	public var tableSelectedColumn:Int = 0;
	public var tableSortColumn:Int = 0;
	public var tableSortAscending:Bool = true;
	public var tableSortRevision:Int = 0;

	public var treeSelectedKey:String = "packages/ui/widgets/ListView.hx";
	public var treeLastExpanded:String = "none";
	public var treeLastActivated:String = "none";

	public var gridSelectedRow:Int = 0;
	public var gridSelectedCol:Int = 0;

	@:unobservable public final tableColumns:Array<TableColumn>;
	@:unobservable final packages:Array<PackageRow>;

	public function new() {
		tableColumns = [
			TableColumn("name", "Package", 190.0),
			TableColumn("category", "Category", 130.0),
			TableColumn("status", "Status", 105.0),
			TableColumn("modules", "Modules", 95.0),
			TableColumn("buildMs", "Build", 110.0)
		];
		packages = [
			{name: "haxeon-ui", category: "Interface", status: "Stable", modules: 148, buildMs: 420},
			{name: "haxeon-gpu", category: "Graphics", status: "Stable", modules: 64, buildMs: 280},
			{name: "haxeon-canvas", category: "Graphics", status: "Stable", modules: 42, buildMs: 195},
			{name: "haxeon-platform", category: "Runtime", status: "Stable", modules: 53, buildMs: 240},
			{name: "haxeon-rpc", category: "Networking", status: "Beta", modules: 29, buildMs: 135},
			{name: "haxeon-wire", category: "Serialization", status: "Stable", modules: 24, buildMs: 112},
			{name: "haxeon-audio", category: "Media", status: "Beta", modules: 19, buildMs: 96},
			{name: "haxeon-text", category: "Typography", status: "Stable", modules: 31, buildMs: 158},
			{name: "haxeon-layout", category: "Interface", status: "Stable", modules: 22, buildMs: 108},
			{name: "haxeon-docking", category: "Workspace", status: "Tuning", modules: 16, buildMs: 88},
			{name: "haxeon-plotting", category: "Diagnostics", status: "Beta", modules: 11, buildMs: 64},
			{name: "haxeon-properties", category: "Workspace", status: "Stable", modules: 18, buildMs: 92},
			{name: "haxeon-cli", category: "Tooling", status: "Stable", modules: 77, buildMs: 365},
			{name: "haxeon-lsp", category: "Tooling", status: "Tuning", modules: 58, buildMs: 310},
			{name: "haxeon-wasm", category: "Backend", status: "Beta", modules: 45, buildMs: 225},
			{name: "haxeon-hl", category: "Backend", status: "Stable", modules: 82, buildMs: 390}
		];
	}

	public function sortedPackages():Array<PackageRow> {
		var result = packages.copy();
		if (tableSortColumn < 0 || tableSortColumn >= tableColumns.length)
			return result;
		var key = tableColumns[tableSortColumn].key;
		var dir = tableSortAscending ? 1 : -1;
		result.sort((a, b) -> {
			var cmp = switch key {
				case "name": compareStrings(a.name, b.name);
				case "category": compareStrings(a.category, b.category);
				case "status": compareStrings(a.status, b.status);
				case "modules": a.modules - b.modules;
				case "buildMs": a.buildMs - b.buildMs;
				default: 0;
			};
			return cmp * dir;
		});
		return result;
	}

	static function compareStrings(a:String, b:String):Int {
		if (a < b) return -1;
		if (a > b) return 1;
		return 0;
	}
}

private class ShowcaseListModel implements ListViewModel {
	final explorer:UiExplorer;
	final demo:ListsDemoState;

	public function new(explorer:UiExplorer, demo:ListsDemoState) {
		this.explorer = explorer;
		this.demo = demo;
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
		var selected = demo.selectedListRow == index;
		var light = explorer.state.lightTheme;
		var bg = if (selected) {
			light ? UiExplorer.color(0.84, 0.90, 1.0) : UiExplorer.color(0.16, 0.25, 0.40);
		} else {
			light
				? (index % 2 == 0 ? UiExplorer.color(0.98, 0.99, 1.0) : UiExplorer.color(0.93, 0.95, 0.99))
				: (index % 2 == 0 ? UiExplorer.color(0.10, 0.13, 0.19) : UiExplorer.color(0.12, 0.16, 0.23));
		};
		var rowStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(UiExplorer.LIST_ROW_HEIGHT),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 10.0,
			padding = Insets(10.0, 4.0, 10.0, 4.0),
			background = bg
		};
		var badgeText = switch (index % 4) {
			case 0: "OK";
			case 1: "SYNC";
			case 2: "WARN";
			default: "IDLE";
		};
		var badgeBg = switch (index % 4) {
			case 0: UiExplorer.color(0.14, 0.58, 0.36);
			case 1: UiExplorer.color(0.18, 0.46, 0.86);
			case 2: UiExplorer.color(0.78, 0.48, 0.08);
			default: UiExplorer.color(0.42, 0.46, 0.56);
		};
		var badgeStyle = LayoutStyle {
			width = LayoutAxis.fixed(46.0),
			height = LayoutAxis.fixed(20.0),
			padding = Insets(6.0, 2.0, 6.0, 2.0),
			childAlignX = LayoutAlignmentX.Center,
			childAlignY = LayoutAlignmentY.Center,
			childDistribution = LayoutDistribution.Center,
			background = badgeBg,
			radius = CornerRadii.all(4.0)
		};
		var titleStyle = LayoutStyle {width = LayoutAxis.grow()};
		return Row([
			Keyed("badge", Padding(Text(badgeText, null, UiExplorer.color(1.0, 1.0, 1.0),
				TextStyleOverride(null, Length.rem(0.625), null, null, null, TextWrap.None)),
				Insets(0.0, 0.0, 0.0, 0.0), badgeStyle)),
			Keyed("title", Text('ROW ${index + 1}  ·  Worker shard ${index % 64}', titleStyle, null,
				TextStyleOverride(null, Length.rem(0.8125), null, null, null, TextWrap.None))),
			Keyed("meta", Text('${((index * 17) % 90) + 10} µs', null, explorer.paletteMuted(),
				TextStyleOverride(null, Length.rem(0.6875), null, null, null, TextWrap.None)))
		], rowStyle);
	}

	public function revision():Int
		return (explorer.state.lightTheme ? 1 : 2) + demo.selectedListRow * 4;
}

private class ProjectTreeModel implements TreeViewModel {
	final explorer:UiExplorer;
	final roots:Array<TreeRootMetadata>;
	final children:Map<String, Array<String>>;
	final labels:Map<String, String>;

	public function new(explorer:UiExplorer) {
		this.explorer = explorer;
		roots = [
			TreeRootMetadata("packages", true),
			TreeRootMetadata("examples", false),
			TreeRootMetadata("scripts", false),
			TreeRootMetadata("haxeon.toml", false)
		];
		children = [
			"packages" => ["packages/ui", "packages/gpu", "packages/canvas"],
			"packages/ui" => ["packages/ui/haxeon.toml", "packages/ui/widgets", "packages/ui/docking"],
			"packages/ui/widgets" => [
				"packages/ui/widgets/ListView.hx",
				"packages/ui/widgets/TableView.hx",
				"packages/ui/widgets/TreeView.hx",
				"packages/ui/widgets/VirtualGrid.hx"
			],
			"packages/ui/docking" => [
				"packages/ui/docking/DockWorkspace.hx",
				"packages/ui/docking/DockNode.hx"
			],
			"packages/gpu" => ["packages/gpu/Renderer.hx", "packages/gpu/CommandBuffer.hx"],
			"packages/canvas" => ["packages/canvas/Canvas.hx", "packages/canvas/Path.hx"],
			"examples" => ["examples/ui_showcase", "examples/gpu_triangle"],
			"examples/ui_showcase" => ["examples/ui_showcase/UiExplorer.hx", "examples/ui_showcase/ExplorerCatalog.hx"],
			"scripts" => ["scripts/haxeon", "scripts/bootstrap-compiler.sh"]
		];
		labels = [
			"packages" => "packages/",
			"packages/ui" => "ui/",
			"packages/ui/haxeon.toml" => "haxeon.toml",
			"packages/ui/widgets" => "widgets/",
			"packages/ui/widgets/ListView.hx" => "ListView.hx",
			"packages/ui/widgets/TableView.hx" => "TableView.hx",
			"packages/ui/widgets/TreeView.hx" => "TreeView.hx",
			"packages/ui/widgets/VirtualGrid.hx" => "VirtualGrid.hx",
			"packages/ui/docking" => "docking/",
			"packages/ui/docking/DockWorkspace.hx" => "DockWorkspace.hx",
			"packages/ui/docking/DockNode.hx" => "DockNode.hx",
			"packages/gpu" => "gpu/",
			"packages/gpu/Renderer.hx" => "Renderer.hx",
			"packages/gpu/CommandBuffer.hx" => "CommandBuffer.hx",
			"packages/canvas" => "canvas/",
			"packages/canvas/Canvas.hx" => "Canvas.hx",
			"packages/canvas/Path.hx" => "Path.hx",
			"examples" => "examples/",
			"examples/ui_showcase" => "ui_showcase/",
			"examples/ui_showcase/UiExplorer.hx" => "UiExplorer.hx",
			"examples/ui_showcase/ExplorerCatalog.hx" => "ExplorerCatalog.hx",
			"examples/gpu_triangle" => "gpu_triangle/",
			"scripts" => "scripts/",
			"scripts/haxeon" => "haxeon",
			"scripts/bootstrap-compiler.sh" => "bootstrap-compiler.sh",
			"haxeon.toml" => "haxeon.toml"
		];
	}

	public function rootCount():Int
		return roots.length;

	public function rootRange(start:Int, count:Int):Array<TreeRootMetadata> {
		var result:Array<TreeRootMetadata> = [];
		var end = (start + count).min(roots.length);
		for (index in start...end)
			result.push(roots[index]);
		return result;
	}

	public function childCount(parentKey:String):Int {
		var list = children.get(parentKey);
		return list == null ? 0 : list.length;
	}

	public function childKeyAt(parentKey:String, index:Int):String {
		var list = children.get(parentKey);
		return list == null ? "" : list[index];
	}

	public function initiallyExpanded(key:String):Bool
		return key == "packages" || key == "packages/ui" || key == "packages/ui/widgets";

	public function estimatedExtent():Float
		return 28.0;

	public function extentIsUniform():Bool
		return true;

	public function extentAt(key:String):Float
		return 28.0;

	public function buildItem(key:String):View {
		var isFolder = children.exists(key);
		var label = labels.get(key) ?? key;
		var icon = isFolder ? IconName.FolderOpen : IconName.NewFile;
		var iconColor = isFolder
			? (explorer.state.lightTheme ? UiExplorer.color(0.20, 0.45, 0.85) : UiExplorer.color(0.46, 0.72, 1.0))
			: explorer.paletteMuted();
		return Row([
			Keyed("icon", Icon(icon, Length.rem(0.875), iconColor)),
			Keyed("label", Text(label, null, null, TextStyleOverride.text(Length.rem(0.8125))))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(28.0),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 8.0,
			padding = Insets(4.0, 2.0, 8.0, 2.0)
		});
	}
}

/** The rows the list shows, in a scope of its own: it follows the list's scroll, so scrolling reruns only it. */
private struct ListRangeStatus implements Component implements Equatable {
	public static final Kind = StyleType("list-range-status");

	final explorer:UiExplorer;

	public function new(explorer:UiExplorer) {
		this.explorer = explorer;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` shows the same explorer. */
	public function equals(other:ListRangeStatus):Bool
		return explorer == other.explorer;

	public function body(context:BuildContext):ViewRoot {
		var controller = explorer.state.listScroll;
		controller.revision;
		var first = (controller.offsetY / UiExplorer.LIST_ROW_HEIGHT).toInt() + 1;
		// Before its first layout the list's viewport is its fixed height.
		var viewportHeight = controller.hasMetrics ? controller.viewportHeight : UiExplorer.LIST_HEIGHT;
		var last = ((controller.offsetY + viewportHeight) / UiExplorer.LIST_ROW_HEIGHT).toInt() + 1;
		if (last > UiExplorer.LIST_COUNT)
			last = UiExplorer.LIST_COUNT;
		if (first > UiExplorer.LIST_COUNT)
			first = UiExplorer.LIST_COUNT;
		return Text('Rendering rows ${first}–${last} / ${UiExplorer.LIST_COUNT}', null,
			context.theme.tokens.success).build(context);
	}
}

package haxeon.ui.widgets.collections;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.State;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.Text;

/** Virtualized variable-width table with sticky headers, selection, and sorting. */
class TableView implements View {
	static inline var minimumColumnWidth:Float = 24.0;

	/**
	 * Identifies the table among its siblings, so its scroll position and selection survive rebuilds: required, and
	 * never empty.
	 */
	public final key:String;

	/** How many rows the table has. */
	public final rowCount:Int;

	/** The columns, in display order. */
	public final columns:Array<TableColumn>;

	/** The height of every row, in logical pixels. */
	public final rowHeight:Float;

	/** The height of the header row, in logical pixels. */
	public final headerHeight:Float;

	/** The visible viewport's box, inside which the content scrolls. */
	public final viewportStyle:LayoutStyle;

	/** How many rows past the visible ones are built, and whether row nodes are reused. */
	public final virtualization:VirtualizationPolicy;

	/** The scroll position, which a caller can share to read or move it. */
	public var controller(default, null):ScrollController;

	/** The selected row, or -1 for none. */
	public var selectedRow(default, null):Int;

	/** The selected cell's column, or -1 for none. */
	public var selectedColumn(default, null):Int;

	/** The column the table is sorted by, or -1 for none. */
	public var sortColumn(default, null):Int;

	/** Whether the sort is ascending. */
	public var sortAscending(default, null):Bool;

	/** Called with the newly selected row. */
	public final onRowSelected:Null<Int->Void>;

	/** Called with the row and column of the newly selected cell. */
	public final onCellSelected:Null<Int->Int->Void>;

	/** Called with the column and direction when the user clicks a header to sort; the caller reorders its rows. */
	public final onSort:Null<Int->Bool->Void>;

	/** Called with a column's index and new width when the user resizes it. */
	public final onColumnResized:Null<Int->Float->Void>;
	final cellBuilder:Int->TableColumn->View;
	final rowKeyForIndex:Null<Int->String>;
	final fallbackViewportWidth:Float;
	final fallbackViewportHeight:Float;
	var columnRevision:Int;
	var columnRevisionState:Null<State<Int>>;
	var cellIds:Map<String, WidgetId>;

	/**
	 * A table of `rowCount` rows of `rowHeight` over `columns`, `cellBuilder` building each visible cell. Throws when
	 * `key` is empty.
	 */
	public function new(key:String,
			rowCount:Int,
			columns:Array<TableColumn>,
			rowHeight:Float,
			@:escaping cellBuilder:Int->TableColumn->View,
			?viewportStyle:LayoutStyle,
			?rowKeyForIndex:Int->String,
			?controller:ScrollController,
			viewportWidth:Float = 640.0,
			viewportHeight:Float = 320.0,
			headerHeight:Float = 32.0,
			selectedRow:Int = -1,
			?onRowSelected:Int->Void,
			selectedColumn:Int = 0,
			?onCellSelected:Int->Int->Void,
			?onSort:Int->Bool->Void,
			?onColumnResized:Int->Float->Void,
			?virtualization:VirtualizationPolicy) {
		if (key == null || key.isEmpty() || rowCount < 0 || columns == null || rowHeight <= 0.0 || headerHeight <= 0.0
			|| !finite(rowHeight) || !finite(headerHeight) || cellBuilder == null || viewportWidth <= 0.0
			|| viewportHeight
			<= 0.0 || !finite(viewportWidth) || !finite(viewportHeight) || selectedRow < -1 || selectedRow >= rowCount
			|| selectedColumn < -1 || (columns.length == 0 && selectedColumn >= 0)
			|| (columns.length > 0 && selectedColumn
			>= columns.length))
			throw new Exception("TableView requires stable keys, valid dimensions, and a cell builder");
		var columnKeys:Map<String, Bool> = new Map();
		for (column in columns) {
			if (column == null
				|| columnKeys.exists(column.key)) throw new Exception("Table columns require unique metadata keys");
			columnKeys.set(column.key, true);
		}
		this.key = key;
		this.rowCount = rowCount;
		this.columns = columns.copy();
		this.rowHeight = rowHeight;
		this.headerHeight = headerHeight;
		this.viewportStyle = viewportStyle == null ? defaultViewportStyle(viewportWidth,
			viewportHeight) : viewportStyle;
		this.cellBuilder = cellBuilder;
		this.rowKeyForIndex = rowKeyForIndex;
		this.controller = controller == null ? new ScrollController() : controller;
		this.fallbackViewportWidth = viewportWidth;
		this.fallbackViewportHeight = viewportHeight;
		this.selectedRow = selectedRow;
		this.selectedColumn = selectedColumn;
		this.sortColumn = -1;
		this.sortAscending = true;
		this.onRowSelected = onRowSelected;
		this.onCellSelected = onCellSelected;
		this.onSort = onSort;
		this.onColumnResized = onColumnResized;
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		columnRevision = 0;
		columnRevisionState = null;
		cellIds = new Map();
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(new Key(key), () -> {
			columnRevisionState = context.state(context.id("column-revision"), columnRevision);
			columnRevision = columnRevisionState.value;
			var sortColumnState:State<Int> = context.state(context.id("sort-column"), sortColumn);
			var sortAscendingState:State<Bool> = context.state(context.id("sort-ascending"), sortAscending);
			sortColumn = sortColumnState.value;
			sortAscending = sortAscendingState.value;
			var selectionRow:State<Int> = context.state(context.id("selected-row"), selectedRow);
			var selectionColumn:State<Int> = context.state(context.id("selected-column"), selectedColumn);
			selectedRow = selectionRow.value;
			selectedColumn = selectionColumn.value;
			var selectCell = (row:Int, column:Int) -> {
				if (row < 0 || row >= rowCount || column < 0 || column >= columns.length) return;
				var rowChanged = row != selectedRow;
				var columnChanged = column != selectedColumn;
				if (!rowChanged && !columnChanged) return;
				selectedRow = row;
				selectedColumn = column;
				selectionRow.update(row);
				selectionColumn.update(column);
				if (rowChanged && onRowSelected != null) onRowSelected(row);
				if (onCellSelected != null) onCellSelected(row, column);
			};
			cellIds = new Map();
			var pendingFocus = context.lazyState(context.id("pending-focus-cell"), () -> new TablePendingFocus()).value;
			var handleCellKeyDown = (row:Int, column:Int, id:WidgetId, event:UiEvent) -> {
				var nextRow = row;
				var nextColumn = column;
				switch (event.key) {
					case UiKey.Left:
						nextColumn--;
					case UiKey.Right:
						nextColumn++;
					case UiKey.Up:
						nextRow--;
					case UiKey.Down:
						nextRow++;
					case UiKey.Home:
						nextColumn = 0;
					case UiKey.End:
						nextColumn = columns.length - 1;
					case UiKey.PageUp:
						nextRow -= visibleRowCount();
					case UiKey.PageDown:
						nextRow += visibleRowCount();
					default:
						return;
				}
				nextRow = (rowCount - 1).min(nextRow).max(0);
				nextColumn = (columns.length - 1).min(nextColumn).max(0);
				if (nextRow == row && nextColumn == column) return;
				event.preventDefault();
				selectCell(nextRow, nextColumn);
				var nextKey = cellKey(nextRow, nextColumn);
				var target = cellIds.get(nextKey);
				if (target != null) {
					pendingFocus.cellKey = null;
					context.requestFocus(target);
				} else {
					pendingFocus.cellKey = nextKey;
					controller.jumpTo(columnOffset(nextColumn), nextRow * rowHeight);
				}
			};
			var totalWidth = columnWidthTotal();
			var tableHeight = viewportStyle.height.sizing
				== LayoutSizing.Fixed ? viewportStyle.height.value : fallbackViewportHeight;
			var bodyFallbackHeight = (tableHeight - headerHeight).max(1.0);
			var bodyStyle = viewportStyle;
			if (viewportStyle.height.sizing == LayoutSizing.Fixed) bodyStyle.height =
				LayoutAxis.fixed(bodyFallbackHeight);
			else bodyStyle.height = LayoutAxis.grow();
			var body = new VirtualGrid('${key}-body', rowCount, columns.length, rowHeight, columnWidthAt(0),
				(row:Int,
				column:Int) -> {
					var columnData = columns[column];
					var child = cellBuilder(row, columnData);
					if (child == null)
						throw new Exception('TableView cell builder returned null for $row,${columnData.key}');
					return new TableSelectionCell("selection", child,
						selectionRow.value == row && selectionColumn.value == column);
				}, bodyStyle, (row:Int, column:Int) -> {
				var rowKey = rowKeyForIndex == null ? '$row' : rowKeyForIndex(row);
				if (rowKey == null || rowKey.isEmpty()) throw new Exception('TableView row $row has an empty key');
				return '$rowKey:${columns[column].key}';
			}, controller, fallbackViewportWidth, bodyFallbackHeight, selectCell, (row:Int, column:Int) -> {
				return selectionRow.value == row && selectionColumn.value == column;
			}, handleCellKeyDown, (row:Int, column:Int, id:WidgetId) -> {
				var key = cellKey(row, column);
				cellIds.set(key, id);
				if (pendingFocus.cellKey == key) {
					pendingFocus.cellKey = null;
					context.requestFocusAfterLayout(id);
				}
			}, columnWidths(), virtualization);
			var header = new TableHeader("header", columns, headerHeight, totalWidth, controller, (index:Int,
				delta:Float) -> {
					resizeColumn(index, columns[index].width + delta);
				}, (index:Int) -> {
				toggleSort(index, sortColumnState, sortAscendingState);
			}, sortColumn, sortAscending);
			var children:Array<KeyedView> = [new KeyedView("header", header), new KeyedView("body", body)];
			// The table root owns the grid semantics; the nested body remains a scroll region.
			var semantics = new Semantics(AccessibilityRole.Grid) {
				rowCount = rowCount,
				columnCount = columns.length,
				setSize = rowCount * columns.length
			};
			var grid = new haxeon.ui.core.RootModifier();
			grid.semantics = semantics;
			return context.build(new Column("table-content", children, viewportStyle), grid);
		});
	}

	/** Resizes a column, clamping interactive changes to a usable minimum. */
	public function resizeColumn(index:Int, width:Float):Bool {
		if (index < 0 || index >= columns.length) throw new Exception("Table column index is out of range");
		if (!finite(width)) throw new Exception("Table column width must be finite");
		var next = minimumColumnWidth.max(width);
		if (!columns[index].resize(next)) return false;
		columnRevision++;
		if (columnRevisionState != null) columnRevisionState.update(columnRevision);
		if (onColumnResized != null) onColumnResized(index, next);
		return true;
	}

	function toggleSort(index:Int, sortColumnState:State<Int>, sortAscendingState:State<Bool>):Void {
		if (sortColumn == index) sortAscending = !sortAscending;
		else {
			sortColumn = index;
			sortAscending = true;
		}
		sortColumnState.update(sortColumn);
		sortAscendingState.update(sortAscending);
		if (onSort != null) onSort(sortColumn, sortAscending);
	}

	function visibleRowCount():Int {
		var viewportHeight = controller.hasMetrics && controller.viewportHeight > 0.0
			? controller.viewportHeight : (fallbackViewportHeight - headerHeight);
		return (viewportHeight / rowHeight).ceil().toInt().max(1);
	}

	function cellKey(row:Int, column:Int):String return '$row:$column';

	function columnWidthAt(index:Int):Float return columns.length == 0 ? 1.0 : columns[index].width;

	function columnWidths():Array<Float> {
		var result:Array<Float> = [];
		for (column in columns) result.push(column.width);
		return result;
	}

	function columnOffset(index:Int):Float {
		var result = 0.0;
		for (columnIndex in 0...index) result += columns[columnIndex].width;
		return result;
	}

	function columnWidthTotal():Float {
		var result = 0.0;
		for (column in columns) result += column.width;
		return result;
	}

	static function defaultViewportStyle(width:Float, height:Float):LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.fixed(width), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

private class TableHeader implements View {
	final key:String;
	final columns:Array<TableColumn>;
	final headerHeight:Float;
	final totalWidth:Float;
	final controller:ScrollController;
	final onResize:Int->Float->Void;
	final onSort:Int->Void;
	final sortColumn:Int;
	final sortAscending:Bool;

	public function new(key:String,
			columns:Array<TableColumn>,
			headerHeight:Float,
			totalWidth:Float,
			controller:ScrollController,
			@:escaping onResize:Int->Float->Void,
			@:escaping onSort:Int->Void,
			sortColumn:Int,
			sortAscending:Bool) {
		this.key = key;
		this.columns = columns;
		this.headerHeight = headerHeight;
		this.totalWidth = totalWidth;
		this.controller = controller;
		this.onResize = onResize;
		this.onSort = onSort;
		this.sortColumn = sortColumn;
		this.sortAscending = sortAscending;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(new Key(key), () -> {
			var viewportStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(headerHeight),
				clipHorizontal = true,
				clipVertical = true
			};
			var viewport = context.createNode(context.rootId("header-viewport"), LayoutVisualKind.Box, viewportStyle);
			var contentStyle = new LayoutStyle {
				width = LayoutAxis.fixed(totalWidth),
				height = LayoutAxis.fixed(headerHeight),
				transform = Transform2D.identity().translated(-controller.offsetX, 0.0)
			};
			var headerCells:Array<KeyedView> = [];
			for (index in 0...columns.length) {
				var column = columns[index];
				var columnIndex = index;
				headerCells.push(new KeyedView('column:${column.key}', new TableHeaderCell("cell", column, columnIndex,
					headerHeight, sortColumn == columnIndex ? (sortAscending ? " ↑" : " ↓") : "",
					(delta:Float) -> {
						onResize(columnIndex, delta);
					}, () -> {
					onSort(columnIndex);
				})));
			}
			var rowSemantics = new Semantics(AccessibilityRole.Row);
			rowSemantics.columnCount = columns.length;
			var headerRow = new haxeon.ui.core.RootModifier();
			headerRow.semantics = rowSemantics;
			viewport.add(context.build(new Row("header-content", headerCells, contentStyle), headerRow));
			return viewport;
		});
	}
}

private class TableHeaderCell implements View {
	final key:String;
	final column:TableColumn;
	final columnIndex:Int;
	final headerHeight:Float;
	final sortSuffix:String;
	final onResize:Float->Void;
	final onSort:Void->Void;

	public function new(key:String,
			column:TableColumn,
			columnIndex:Int,
			headerHeight:Float,
			sortSuffix:String,
			@:escaping onResize:Float->Void,
			@:escaping onSort:Void->Void) {
		this.key = key;
		this.column = column;
		this.columnIndex = columnIndex;
		this.headerHeight = headerHeight;
		this.sortSuffix = sortSuffix;
		this.onResize = onResize;
		this.onSort = onSort;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(new Key(key), () -> {
			var style = new LayoutStyle {
				width = LayoutAxis.fixed(column.width),
				height = LayoutAxis.fixed(headerHeight),
				background = context.theme.tokens.borderStrong
			};
			var node = context.createNode(context.rootId("table-header-cell"), LayoutVisualKind.Box, style);
			node.focusable = true;
			var semantics = new Semantics(AccessibilityRole.ColumnHeader, column.label) {
				columnIndex = columnIndex,
				actions = AccessibilityAction.Activate
			};
			node.semantics = semantics;
			var drag = context.lazyState(context.id("resize-drag"), () -> new TableColumnResizeState()).value;
			node.on(UiEventKind.PointerDown, (event:UiEvent) -> {
				drag.didResize = false;
				if (event.button != 0 || event.localX < column.width - 8.0) return;
				drag.resizing = true;
				drag.didResize = false;
				drag.lastX = event.globalX;
				event.capturePointer();
				event.preventDefault();
			});
			node.on(UiEventKind.PointerMove, (event:UiEvent) -> {
				if (!drag.resizing) return;
				var delta = event.globalX - drag.lastX;
				drag.lastX = event.globalX;
				if (delta != 0.0) {
					onResize(delta);
					drag.didResize = true;
				}
				event.preventDefault();
			});
			var finishResize = (event:UiEvent) -> {
				if (!drag.resizing) return;
				drag.resizing = false;
				event.releasePointer();
				event.preventDefault();
			};
			node.on(UiEventKind.PointerUp, finishResize);
			node.on(UiEventKind.PointerCancel, finishResize);
			node.onActivate((event:UiEvent) -> {
				if (event.kind == UiEventKind.Click && drag.didResize) {
					drag.didResize = false;
					return;
				}
				onSort();
			});
			node.add(context.withScope(new Key("content"), () -> {
				return new Text(column.label + sortSuffix).build(context);
			}));
			return node;
		});
	}
}

private class TablePendingFocus {
	public var cellKey:Null<String> = null;

	public function new() {}
}

private class TableColumnResizeState {
	public var resizing:Bool = false;
	public var didResize:Bool = false;
	public var lastX:Float = 0.0;

	public function new() {}
}

private class TableSelectionCell implements View {
	final key:String;
	final child:View;
	final selected:Bool;

	public function new(key:String, child:View, selected:Bool) {
		this.key = key;
		this.child = child;
		this.selected = selected;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(new Key(key), () -> {
			var style = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				background = selected ? context.theme.tokens.selection : Color.rgba(0.0, 0.0, 0.0, 0.0)
			};
			var node = context.createNode(context.rootId("table-selection"), LayoutVisualKind.Box, style);
			node.add(context.withScope(new Key("content"), () -> child.build(context)));
			return node;
		});
	}
}

/** Stable metadata describing one resizable table column. */
class TableColumn {
	/** Identifies the column. */
	public final key:String;
	/** The header text. */
	public final label:String;
	/** The width, in logical pixels; the user can resize it. */
	public var width(default, null):Float;

	/** A column headed `label`, `width` pixels wide. */
	public function new(key:String, label:String, width:Float) {
		if (key == null || key.isEmpty() || width <= 0.0 || !finite(width))
			throw new Exception("Table columns require a stable key and finite positive width");
		this.key = key;
		this.label = label == null ? "" : label;
		this.width = width;
	}

	/** Updates the logical width and reports whether it changed. */
	public function resize(next:Float):Bool {
		if (next <= 0.0 || !finite(next))
			throw new Exception("Table column width must be finite and positive");
		if (next == width)
			return false;
		width = next;
		return true;
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}

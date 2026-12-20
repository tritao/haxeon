package haxeon.ui.widgets.collections;

import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle.FontWeight;
import haxeon.ui.Transform2D;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.Text;

/** Virtualized variable-width table with sticky headers, selection, and sorting. */
struct TableView implements Stateful<TableState> implements Equatable {
	static final SlotKey = haxeon.ui.core.Key("table-view");

	/** The kind of component it is, "table-view". */
	public static final Kind = StyleType("table-view");

	static inline var minimumColumnWidth:Float = 24.0;

	/**
	 * Identifies the table among its siblings, so its scroll position and selection survive rebuilds: required, and
	 * never empty.
	 */

	/** How many rows the table has. */
	public final rowCount:Int;

	/** The columns, in display order: a resize changes the caller's column. */
	public final columns:Array<TableColumn>;

	/** The height of every row, in logical pixels. */
	public final rowHeight:Float;

	/** The height of the header row, in logical pixels. */
	public final headerHeight:Float;

	/** The visible viewport's box, inside which the content scrolls. */
	public final viewportStyle:LayoutStyle;

	/** How many rows past the visible ones are built, and whether row nodes are reused. */
	public final virtualization:VirtualizationPolicy;

	/**
	 * The caller's scroll position, to read or move it. Without one the table keeps its own, which lives as long as its
	 * mount.
	 */
	public final controller:Null<ScrollController>;

	/**
	 * The row the caller selects, or -1 for none. The table takes it when the caller gives a different one; the user's
	 * selection lasts until then, as long as the table's mount.
	 */
	public final selectedRow:Int;

	/** The selected cell's column, or -1 for none, taken as `selectedRow` is. */
	public final selectedColumn:Int;

	/** The column the caller sorts by, or -1 for none, taken as `selectedRow` is. */
	public final sortColumn:Int;

	/** Whether the caller's sort is ascending, taken as `selectedRow` is. */
	public final sortAscending:Bool;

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

	/**
	 * A table of `rowCount` rows of `rowHeight` over `columns`, `cellBuilder` building each visible cell. Throws when
	 * `key` is empty.
	 */
	public function new(rowCount:Int,
			columns:Array<TableColumn>,
			rowHeight:Float,
			escaping cellBuilder:Int->TableColumn->View,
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
			sortColumn:Int = -1,
			sortAscending:Bool = true,
			?onSort:Int->Bool->Void,
			?onColumnResized:Int->Float->Void,
			?virtualization:VirtualizationPolicy) {
		if (rowCount < 0 || columns == null || rowHeight <= 0.0 || headerHeight <= 0.0
			|| !finite(rowHeight) || !finite(headerHeight) || cellBuilder == null || viewportWidth <= 0.0
			|| viewportHeight
			<= 0.0 || !finite(viewportWidth) || !finite(viewportHeight) || selectedRow < -1 || selectedRow >= rowCount
			|| selectedColumn < -1 || (columns.length == 0 && selectedColumn >= 0)
			|| (columns.length > 0 && selectedColumn
			>= columns.length) || sortColumn < -1 || sortColumn >= columns.length)
			throw Exception("TableView requires stable keys, valid dimensions, and a cell builder");
		var columnKeys:Map<String, Bool> = Map();
		for (column in columns) {
			if (column == null
				|| columnKeys.exists(column.key)) throw Exception("Table columns require unique metadata keys");
			columnKeys.set(column.key, true);
		}
		this.rowCount = rowCount;
		this.columns = columns.copy();
		this.rowHeight = rowHeight;
		this.headerHeight = headerHeight;
		this.viewportStyle = viewportStyle == null ? defaultViewportStyle(viewportWidth,
			viewportHeight) : viewportStyle;
		this.cellBuilder = cellBuilder;
		this.rowKeyForIndex = rowKeyForIndex;
		this.controller = controller;
		this.fallbackViewportWidth = viewportWidth;
		this.fallbackViewportHeight = viewportHeight;
		this.selectedRow = selectedRow;
		this.selectedColumn = selectedColumn;
		this.sortColumn = sortColumn;
		this.sortAscending = sortAscending;
		this.onRowSelected = onRowSelected;
		this.onCellSelected = onCellSelected;
		this.onSort = onSort;
		this.onColumnResized = onColumnResized;
		this.virtualization = virtualization == null ? VirtualizationPolicy() : virtualization;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same TableView. */
	public function equals(other:TableView):Bool {
		if (columns.length != other.columns.length) return false;
		for (index in 0...columns.length) if (columns[index] != other.columns[index]) return false;
		return rowCount == other.rowCount && rowHeight == other.rowHeight
			&& headerHeight == other.headerHeight && cellBuilder == other.cellBuilder
			&& rowKeyForIndex == other.rowKeyForIndex && controller == other.controller
			&& selectedRow == other.selectedRow && selectedColumn == other.selectedColumn
			&& sortColumn == other.sortColumn && sortAscending == other.sortAscending
			&& onRowSelected == other.onRowSelected && onCellSelected == other.onCellSelected && onSort == other.onSort
			&& onColumnResized == other.onColumnResized && virtualization == other.virtualization
			&& fallbackViewportWidth == other.fallbackViewportWidth
			&& fallbackViewportHeight == other.fallbackViewportHeight
			&& std.Diff.mask(viewportStyle, other.viewportStyle) == 0;
	}

	public function createState(context:BuildContext):TableState
		return TableState(selectedRow, selectedColumn, sortColumn, sortAscending);

	public function updateState(state:TableState):Void
		state.adopt(selectedRow, selectedColumn, sortColumn, sortAscending);

	public function body(context:BuildContext, state:TableState):ViewRoot {
		var controller = this.controller ?? state.scroll;
		// A resize changes the caller's columns in place: their revision is what runs the body again.
		var _ = state.columnRevision;
		var selectCell = (row:Int, column:Int) -> {
			if (row < 0 || row >= rowCount || column < 0 || column >= columns.length) return;
			var rowChanged = row != state.selectedRow;
			var columnChanged = column != state.selectedColumn;
			if (!rowChanged && !columnChanged) return;
			state.selectedRow = row;
			state.selectedColumn = column;
			if (rowChanged && onRowSelected != null) onRowSelected(row);
			if (onCellSelected != null) onCellSelected(row, column);
		};
		var cellIds:Map<String, NodeId> = Map();
		var handleCellKeyDown = (row:Int, column:Int, id:NodeId, event:UiEvent) -> {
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
					nextRow -= visibleRowCount(controller);
				case UiKey.PageDown:
					nextRow += visibleRowCount(controller);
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
				state.pendingFocus = null;
				context.requestFocus(target);
			} else {
				state.pendingFocus = nextKey;
				controller.jumpTo(columnOffset(nextColumn), nextRow * rowHeight);
			}
		};
		var totalWidth = columnWidthTotal();
		var tableHeight = viewportStyle.height.sizing
			== LayoutSizing.Fixed ? viewportStyle.height.value : fallbackViewportHeight;
		var bodyFallbackHeight = (tableHeight - headerHeight).max(1.0);
		var bodyStyle = viewportStyle;
		if (viewportStyle.height.sizing == LayoutSizing.Fixed) bodyStyle.height = LayoutAxis.fixed(bodyFallbackHeight);
		else bodyStyle.height = LayoutAxis.grow();
		var body = VirtualGrid(rowCount, columns.length, rowHeight, columnWidthAt(0),
			(row:Int,
			column:Int) -> {
				var columnData = columns[column];
				var child = cellBuilder(row, columnData);
				if (child == null)
					throw Exception('TableView cell builder returned null for $row,${columnData.key}');
				return TableSelectionCell(child,
					state.selectedRow == row,
					state.selectedRow == row && state.selectedColumn == column);
			}, bodyStyle, (row:Int, column:Int) -> {
			var rowKey = rowKeyForIndex == null ? '$row' : rowKeyForIndex(row);
			if (rowKey == null || rowKey.isEmpty()) throw Exception('TableView row $row has an empty key');
			return '$rowKey:${columns[column].key}';
		}, controller, fallbackViewportWidth, bodyFallbackHeight, selectCell, (row:Int, column:Int) -> {
			return state.selectedRow == row && state.selectedColumn == column;
		}, handleCellKeyDown, (row:Int, column:Int, id:NodeId) -> {
			var key = cellKey(row, column);
			cellIds.set(key, id);
			if (state.pendingFocus == key) {
				state.pendingFocus = null;
				context.requestFocusAfterLayout(id);
			}
		}, columnWidths(), virtualization);
		var header = TableHeader(columns, headerHeight, totalWidth, controller, (index:Int,
			delta:Float) -> {
				resizeColumn(state, index, columns[index].width + delta);
			}, (index:Int) -> {
			toggleSort(state, index);
		}, state.sortColumn, state.sortAscending);
		var children:Array<Keyed> = [Keyed("header", header), Keyed("body", body)];
		var rootStyle = viewportStyle;
		rootStyle.clipHorizontal = true;
		rootStyle.clipVertical = true;
		// The table root owns the grid semantics; the nested body remains a scroll region.
		var semantics = Semantics(AccessibilityRole.Grid, setSize: rowCount * columns.length, rowCount:,
			columnCount: columns.length);
		var grid = haxeon.ui.core.RootModifier();
		grid.semantics = semantics;
		return context.build(Column(children, rootStyle), grid);
	}

	/** Resizes a column, clamping interactive changes to a usable minimum. */
	function resizeColumn(state:TableState, index:Int, width:Float):Void {
		if (index < 0 || index >= columns.length) throw Exception("Table column index is out of range");
		if (!finite(width)) throw Exception("Table column width must be finite");
		var next = minimumColumnWidth.max(width);
		if (!columns[index].resize(next)) return;
		state.columnRevision++;
		if (onColumnResized != null) onColumnResized(index, next);
	}

	function toggleSort(state:TableState, index:Int):Void {
		if (state.sortColumn == index) state.sortAscending = !state.sortAscending;
		else {
			state.sortColumn = index;
			state.sortAscending = true;
		}
		if (onSort != null) onSort(state.sortColumn, state.sortAscending);
	}

	function visibleRowCount(controller:ScrollController):Int {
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
		var result = LayoutStyle {width = LayoutAxis.fixed(width), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/**
 * The state of one mounted `TableView` (ADR 0044): its own scroll position, used when the caller gives none, the
 * selection and sort, which a different value from the caller replaces, and the revision of its columns' widths.
 */
class TableState implements Observable {
	internal var selectedRow:Int;
	internal var selectedColumn:Int;
	internal var columnRevision:Int = 0;

	/** The caller's last selection and sort, which only a different value replaces. */
	@:unobservable internal var givenRow:Int;
	@:unobservable internal var givenColumn:Int;
	@:unobservable internal var givenSortColumn:Int;
	@:unobservable internal var givenSortAscending:Bool;

	@:unobservable internal final scroll:ScrollController = ScrollController();
	/** The cell keyboard navigation moved to before it was built: it takes focus once it is. */
	@:unobservable internal var pendingFocus:Null<String> = null;

	internal function new(row:Int, column:Int, internal var sortColumn:Int, internal var sortAscending:Bool) {
		selectedRow = row;
		selectedColumn = column;
		givenRow = row;
		givenColumn = column;
		givenSortColumn = sortColumn;
		givenSortAscending = sortAscending;
	}

	/** Takes the caller's selection and sort where they differ from the last ones it gave. */
	internal function adopt(row:Int, column:Int, sortColumn:Int, sortAscending:Bool):Void {
		if (row != givenRow || column != givenColumn) {
			givenRow = row;
			givenColumn = column;
			selectedRow = row;
			selectedColumn = column;
		}
		if (sortColumn != givenSortColumn || sortAscending != givenSortAscending) {
			givenSortColumn = sortColumn;
			givenSortAscending = sortAscending;
			this.sortColumn = sortColumn;
			this.sortAscending = sortAscending;
		}
	}
}

private class TableHeader implements View {
	static final SlotKey = Key("header");

	final onResize:Int->Float->Void;
	final onSort:Int->Void;

	public function new(final columns:Array<TableColumn>,
			final headerHeight:Float,
			final totalWidth:Float,
			final controller:ScrollController,
			escaping onResize:Int->Float->Void,
			escaping onSort:Int->Void,
			final sortColumn:Int,
			final sortAscending:Bool) {
		this.onResize = onResize;
		this.onSort = onSort;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var tokens = context.theme.tokens;
			var viewportStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(headerHeight),
				direction = LayoutDirection.TopToBottom,
				background = tokens.surfaceRaised,
				clipHorizontal = true,
				clipVertical = true
			};
			var viewport = context.createNode(context.rootId("header-viewport"), LayoutVisualKind.Box, viewportStyle);
			var rowHeight = (headerHeight - 1.0).max(1.0);
			var contentStyle = LayoutStyle {
				width = LayoutAxis.fixed(totalWidth),
				height = LayoutAxis.fixed(rowHeight),
				transform = Transform2D.identity().translated(-controller.offsetX, 0.0)
			};
			var headerCells:Array<Keyed> = [];
			for (index in 0...columns.length) {
				var column = columns[index];
				var columnIndex = index;
				var sorted = sortColumn == columnIndex;
				headerCells.push(Keyed('column:${column.key}', TableHeaderCell(column, columnIndex,
					rowHeight, sorted ? (sortAscending ? "↑" : "↓") : "",
					index < columns.length - 1,
					(delta:Float) -> {
						onResize(columnIndex, delta);
					}, () -> {
					onSort(columnIndex);
				})));
			}
			var rowSemantics = Semantics(AccessibilityRole.Row, columnCount: columns.length);
			var headerRow = haxeon.ui.core.RootModifier();
			headerRow.semantics = rowSemantics;
			viewport.add(context.build(Row(headerCells, contentStyle), headerRow));
			var divider = context.createNode(context.rootId("header-divider"), LayoutVisualKind.Box, LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(1.0),
				background = tokens.border
			});
			viewport.add(divider);
			return viewport;
		});
	}
}

private struct TableHeaderCell implements Stateful<TableColumnResizeState> implements Equatable {
	/** The kind of component it is, "table-header-cell". */
	public static final Kind = StyleType("table-header-cell");

	final onResize:Float->Void;
	final onSort:Void->Void;

	public function new(final column:TableColumn,
			final columnIndex:Int,
			final headerHeight:Float,
			final sortSuffix:String,
			final showDivider:Bool,
			escaping onResize:Float->Void,
			escaping onSort:Void->Void) {
		this.onResize = onResize;
		this.onSort = onSort;
	}

	public function kind():StyleType
		return Kind;

	/** Never equal: its callbacks and column read the table's state as it is now. */
	public function equals(other:TableHeaderCell):Bool
		return false;

	public function createState(context:BuildContext):TableColumnResizeState
		return TableColumnResizeState();

	public function body(context:BuildContext, drag:TableColumnResizeState):ViewRoot {
		var tokens = context.theme.tokens;
		var isSorted = !sortSuffix.isEmpty();
		var style = LayoutStyle {
			width = LayoutAxis.fixed(column.width),
			height = LayoutAxis.fixed(headerHeight),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childDistribution = LayoutDistribution.SpaceBetween,
			padding = Insets(10.0, 0.0, 0.0, 0.0),
			background = drag.hovered || drag.resizing ? tokens.surfaceHover : tokens.surfaceRaised
		};
		var node = context.createNode(context.rootId("table-header-cell"), LayoutVisualKind.Box, style);
		node.focusable = true;
		var semantics = Semantics(AccessibilityRole.ColumnHeader, column.label,
			actions: AccessibilityAction.Activate, columnIndex:);
		node.semantics = semantics;
		node.on(UiEventKind.HoverEnter, (_:UiEvent) -> {
			drag.hovered = true;
		});
		node.on(UiEventKind.HoverLeave, (_:UiEvent) -> {
			drag.hovered = false;
		});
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
		var labelRowStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childGap = 4.0,
			padding = Insets(0.0, 0.0, 6.0, 0.0)
		};
		var labelChildren:Array<Keyed> = [
			Keyed("label", Text(column.label, null,
				isSorted ? tokens.textPrimary : tokens.textSecondary,
				TextStyleOverride.text(12.0, fontWeight: FontWeight.SemiBold)))
		];
		if (isSorted)
			labelChildren.push(Keyed("sort", Text(sortSuffix, null, tokens.accent,
				TextStyleOverride.text(12.0, fontWeight: FontWeight.SemiBold))));
		node.add(context.buildKeyed(Key("content"), Row(labelChildren, labelRowStyle)));
		if (showDivider) {
			var grip = context.createNode(context.rootId("table-header-divider"), LayoutVisualKind.Box, LayoutStyle {
				width = LayoutAxis.fixed(1.0),
				height = LayoutAxis.fixed((headerHeight * 0.5).max(12.0)),
				background = drag.resizing ? tokens.accent : tokens.separator
			});
			node.add(grip);
		}
		return node;
	}
}

internal class TableColumnResizeState implements Observable {
	public var resizing:Bool = false;
	public var hovered:Bool = false;
	@:unobservable public var didResize:Bool = false;
	@:unobservable public var lastX:Float = 0.0;

	public function new() {}
}

private class TableSelectionCell implements View {
	static final SlotKey = Key("selection");


	public function new(final child:View, final rowSelected:Bool, final cellSelected:Bool) {}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var tokens = context.theme.tokens;
			var style = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				direction = LayoutDirection.TopToBottom,
				background = cellSelected
					? tokens.selection : (rowSelected ? tokens.surfaceHover : Color.rgba(0.0, 0.0, 0.0, 0.0))
			};
			var node = context.createNode(context.rootId("table-selection"), LayoutVisualKind.Box, style);
			var bodyWrap = context.createNode(context.rootId("table-cell-body"), LayoutVisualKind.Box, LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				direction = LayoutDirection.LeftToRight,
				childAlignY = LayoutAlignmentY.Center
			});
			bodyWrap.add(context.buildKeyed(Key("content"), child));
			node.add(bodyWrap);
			var hairline = context.createNode(context.rootId("table-row-divider"), LayoutVisualKind.Box, LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(1.0),
				background = tokens.separator
			});
			node.add(hairline);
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
	public private(set) var width:Float;

	/** A column headed `label`, `width` pixels wide. */
	public function new(key:String, label:String, width:Float) {
		if (width <= 0.0 || !finite(width))
			throw Exception("Table columns require finite positive width");
		this.key = key;
		this.label = label == null ? "" : label;
		this.width = width;
	}

	/** Updates the logical width and reports whether it changed. */
	public function resize(next:Float):Bool {
		if (next <= 0.0 || !finite(next))
			throw Exception("Table column width must be finite and positive");
		if (next == width)
			return false;
		width = next;
		return true;
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}

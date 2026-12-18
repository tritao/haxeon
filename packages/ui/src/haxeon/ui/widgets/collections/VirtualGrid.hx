package haxeon.ui.widgets.collections;

import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.layout.Spacer;

import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.collections.VirtualWindow;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRange;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRows;
/** Fixed-row virtual grid with optional variable-width columns. */
struct VirtualGrid implements Stateful<VirtualGridState> implements Equatable {
	static final SlotKey = new haxeon.ui.core.Key("virtual-grid");

	/** The kind of component it is, "virtual-grid". */
	public static final Kind = new StyleType("virtual-grid");


	/** How many rows the grid has. */
	public final rowCount:Int;

	/** How many columns it has. */
	public final columnCount:Int;

	/** The height of every row, in logical pixels. */
	public final rowHeight:Float;

	/** The width of every column, in logical pixels. */
	public final columnWidth:Float;

	/** The visible viewport's box, inside which the content scrolls. */
	public final viewportStyle:LayoutStyle;

	/** How many items past the visible ones are built, and whether item nodes are reused. */
	public final virtualization:VirtualizationPolicy;

	/**
	 * The caller's scroll position, to read or move it. Without one the grid keeps its own, which lives as long as its
	 * mount.
	 */
	public final controller:Null<ScrollController>;

	final cellBuilder:Int->Int->View;
	final keyForCell:Null<Int->Int->String>;
	final onCellActivate:Null<Int->Int->Void>;
	final cellSelected:Null<Int->Int->Bool>;
	final onCellKeyDown:Null<Int->Int->NodeId->UiEvent->Void>;
	final onCellBuilt:Null<Int->Int->NodeId->Void>;
	final columnWidths:Null<Array<Float>>;
	final fallbackViewportWidth:Float;
	final fallbackViewportHeight:Float;

	/**
	 * A grid of `rowCount` by `columnCount` cells, `cellBuilder` building each visible one. Throws when `key` is
	 * empty.
	 */
	public function new(rowCount:Int,
			columnCount:Int,
			rowHeight:Float,
			columnWidth:Float,
			@:escaping cellBuilder:Int->Int->View,
			?viewportStyle:LayoutStyle,
			?keyForCell:Int->Int->String,
			?controller:ScrollController,
			viewportWidth:Float = 320.0,
			viewportHeight:Float = 240.0,
			?onCellActivate:Int->Int->Void,
			?cellSelected:Int->Int->Bool,
			?onCellKeyDown:Int->Int->NodeId->UiEvent->Void,
			?onCellBuilt:Int->Int->NodeId->Void,
			?columnWidths:Array<Float>,
			?virtualization:VirtualizationPolicy) {
		if (rowCount < 0
			|| columnCount < 0 || rowHeight <= 0.0 || columnWidth <= 0.0 || !finite(rowHeight) || !finite(columnWidth)
			|| cellBuilder == null || viewportWidth <= 0.0 || viewportHeight <= 0.0 || !finite(viewportWidth)
			|| !finite(viewportHeight))
			throw new Exception("VirtualGrid requires stable keys, valid dimensions, and a cell builder");
		this.rowCount = rowCount;
		this.columnCount = columnCount;
		this.rowHeight = rowHeight;
		this.columnWidth = columnWidth;
		this.cellBuilder = cellBuilder;
		this.keyForCell = keyForCell;
		this.onCellActivate = onCellActivate;
		this.cellSelected = cellSelected;
		this.onCellKeyDown = onCellKeyDown;
		this.onCellBuilt = onCellBuilt;
		if (columnWidths != null
			&& columnWidths.length != columnCount)
			throw new Exception("VirtualGrid column extents must match the column count");
		if (columnWidths != null) for (width in columnWidths) if (width <= 0.0
			|| !finite(width)) throw new Exception("VirtualGrid column extents must be finite and positive");
		this.columnWidths = columnWidths == null ? null : columnWidths.copy();
		this.virtualization = virtualization == null ? new VirtualizationPolicy() : virtualization;
		this.viewportStyle = viewportStyle == null ? defaultViewportStyle(viewportWidth,
			viewportHeight) : viewportStyle;
		this.controller = controller;
		this.fallbackViewportWidth = viewportWidth;
		this.fallbackViewportHeight = viewportHeight;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same VirtualGrid. */
	public function equals(other:VirtualGrid):Bool {
		return rowCount == other.rowCount && columnCount == other.columnCount
			&& rowHeight == other.rowHeight && columnWidth == other.columnWidth && cellBuilder == other.cellBuilder
			&& keyForCell == other.keyForCell && controller == other.controller
			&& onCellActivate == other.onCellActivate && cellSelected == other.cellSelected
			&& onCellKeyDown == other.onCellKeyDown && onCellBuilt == other.onCellBuilt
			&& sameWidths(columnWidths, other.columnWidths) && virtualization == other.virtualization
			&& fallbackViewportWidth == other.fallbackViewportWidth
			&& fallbackViewportHeight == other.fallbackViewportHeight
			&& haxeon.Diff.mask(viewportStyle, other.viewportStyle) == 0;
	}

	static function sameWidths(a:Null<Array<Float>>, b:Null<Array<Float>>):Bool {
		if (a == null || b == null) return a == b;
		if (a.length != b.length) return false;
		for (index in 0...a.length) if (a[index] != b[index]) return false;
		return true;
	}

	public function createState(context:BuildContext):VirtualGridState
		return new VirtualGridState();

	public function body(context:BuildContext, state:VirtualGridState):ViewRoot {
		var controller = this.controller ?? state.scroll;
		controller.seedViewport(viewportStyle.width.sizing == LayoutSizing.Fixed ? viewportStyle.width.value : 0.0,
			viewportStyle.height.sizing == LayoutSizing.Fixed ? viewportStyle.height.value : 0.0);
		state.generation++;
		// The window is a scope of its own, the one part that reads the offset: a scroll runs it alone.
		var scroll = new ScrollView(new VirtualWindow(new GridRows(this, state, controller), state.generation),
			viewportStyle,
			ScrollAxis.Both, controller);
		var root = context.createNode(context.rootId("grid"), LayoutVisualKind.Box);
		var rootStyle = root.style;
		rootStyle.width = viewportStyle.width;
		rootStyle.height = viewportStyle.height;
		root.style = rootStyle;
		var semantics = new Semantics(AccessibilityRole.Grid) {
			rowCount = rowCount,
			columnCount = columnCount,
			setSize = rowCount * columnCount
		};
		root.semantics = semantics;
		var viewport = context.buildKeyed(new Key("scroll-view"), scroll);
		root.add(viewport);
		return root;
	}

	/** The rows and columns the offset and viewport need, with spacers for the rest of the grid. */
	function measureRows(state:VirtualGridState, controller:ScrollController, range:VirtualRange):Void {
		// Virtual content is built for where the offset is: a scroll runs it again.
		controller.follow();
		var viewportWidth = controller.viewportWidth > 0.0 ? controller.viewportWidth
			: (viewportStyle.width.sizing == LayoutSizing.Fixed
			? viewportStyle.width.value : fallbackViewportWidth);
		var viewportHeight = controller.viewportHeight > 0.0 ? controller.viewportHeight
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : fallbackViewportHeight);
		var rowWindow = virtualization.fixed(rowCount, rowHeight, viewportHeight, controller.offsetY);
		var first = 0, last = 0, before = 0.0, after = 0.0, width = columnCount * columnWidth;
		if (columnWidths == null) {
			var fixedColumnWindow = virtualization.fixed(columnCount, columnWidth, viewportWidth, controller.offsetX);
			first = fixedColumnWindow.first;
			last = fixedColumnWindow.last;
			before = first * columnWidth;
			after = (columnCount - last) * columnWidth;
		} else {
			var extentColumnWindow = virtualization.variable(columnWidths, viewportWidth, controller.offsetX);
			first = extentColumnWindow.first;
			last = extentColumnWindow.last;
			before = extentColumnWindow.startOffset(first);
			after = extentColumnWindow.totalExtent - extentColumnWindow.startOffset(last);
			width = extentColumnWindow.totalExtent;
		}
		// Every row shows the columns in view: when they move, every row is described again.
		range.rowsChanged = first != state.firstColumn || last != state.lastColumn || before != state.beforeWidth
			|| after != state.afterWidth || width != state.contentWidth;
		state.firstColumn = first;
		state.lastColumn = last;
		state.beforeWidth = before;
		state.afterWidth = after;
		state.contentWidth = width;
		var shown = rowWindow.count > 0 && last > first;
		range.first = shown ? rowWindow.first : 0;
		range.last = shown ? rowWindow.last : 0;
		range.before = shown ? rowWindow.first * rowHeight : 0.0;
		range.after = shown ? (rowCount - rowWindow.last) * rowHeight : 0.0;
		range.contentStyle = new LayoutStyle {
			width = LayoutAxis.fixed(width),
			height = LayoutAxis.fixed(rowCount * rowHeight)
		};
	}

	function rowView(state:VirtualGridState, row:Int):View
		return new VirtualGridRow(row, rowCount, columnCount, rowHeight, columnWidth, columnWidths,
			state.firstColumn, state.lastColumn, state.beforeWidth, state.afterWidth, state.contentWidth, cellBuilder,
			keyForCell, onCellActivate, cellSelected, onCellKeyDown, onCellBuilt);

	static function defaultViewportStyle(width:Float, height:Float):LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.fixed(width), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

private struct VirtualGridRow implements Component implements Equatable {
	/** The kind of component it is, "virtual-grid-row". */
	public static final Kind = new StyleType("virtual-grid-row");

	final rowIndex:Int;
	final rowCount:Int;
	final columnCount:Int;
	final rowHeight:Float;
	final columnWidth:Float;
	final columnWidths:Null<Array<Float>>;
	final firstColumn:Int;
	final lastColumn:Int;
	final beforeWidth:Float;
	final afterWidth:Float;
	final contentWidth:Float;
	final cellBuilder:Int->Int->View;
	final keyForCell:Null<Int->Int->String>;
	final onCellActivate:Null<Int->Int->Void>;
	final cellSelected:Null<Int->Int->Bool>;
	final onCellKeyDown:Null<Int->Int->NodeId->UiEvent->Void>;
	final onCellBuilt:Null<Int->Int->NodeId->Void>;

	public function new(rowIndex:Int,
			rowCount:Int,
			columnCount:Int,
			rowHeight:Float,
			columnWidth:Float,
			columnWidths:Null<Array<Float>>,
			firstColumn:Int,
			lastColumn:Int,
			beforeWidth:Float,
			afterWidth:Float,
			contentWidth:Float,
			@:escaping cellBuilder:Int->Int->View,
			keyForCell:Null<Int->Int->String>,
			onCellActivate:Null<Int->Int->Void>,
			cellSelected:Null<Int->Int->Bool>,
			onCellKeyDown:Null<Int->Int->NodeId->UiEvent->Void>,
			onCellBuilt:Null<Int->Int->NodeId->Void>) {
		this.rowIndex = rowIndex;
		this.rowCount = rowCount;
		this.columnCount = columnCount;
		this.rowHeight = rowHeight;
		this.columnWidth = columnWidth;
		this.columnWidths = columnWidths;
		this.firstColumn = firstColumn;
		this.lastColumn = lastColumn;
		this.beforeWidth = beforeWidth;
		this.afterWidth = afterWidth;
		this.contentWidth = contentWidth;
		this.cellBuilder = cellBuilder;
		this.keyForCell = keyForCell;
		this.onCellActivate = onCellActivate;
		this.cellSelected = cellSelected;
		this.onCellKeyDown = onCellKeyDown;
		this.onCellBuilt = onCellBuilt;
	}

	/** A row is a component, so what its cells read runs it again alone; a new description always builds it again. */
	public function kind():StyleType
		return Kind;

	/** Never equal: its cell builders read the caller's state as it is now. */
	public function equals(other:VirtualGridRow):Bool
		return false;

	public function body(context:BuildContext):ViewRoot {
		{
			var children:Array<Keyed> = [];
			children.push(new Keyed("before",
				new Spacer(LayoutAxis.fixed(beforeWidth), LayoutAxis.grow())));
			for (column in firstColumn...lastColumn) {
				var cellKey = keyForCell == null ? '$rowIndex:$column' : keyForCell(rowIndex, column);
				if (cellKey == null
					|| cellKey.isEmpty()) throw new Exception('VirtualGrid cell $rowIndex,$column has an empty key');
				var cell = cellBuilder(rowIndex, column);
				if (cell == null) throw new Exception('VirtualGrid cell builder returned null for $rowIndex,$column');
				var cellWidth = columnWidths == null ? columnWidth : columnWidths[column];
				children.push(new Keyed('cell:$cellKey',
					new VirtualGridCell(cell,
					rowCount,
					columnCount,
					rowHeight,
					cellWidth,
					rowIndex,
					column,
					onCellActivate,
					cellSelected,
					onCellKeyDown,
					onCellBuilt)));
			}
			children.push(new Keyed("after",
				new Spacer(LayoutAxis.fixed(afterWidth), LayoutAxis.grow())));
			var style = new LayoutStyle {width = LayoutAxis.fixed(contentWidth), height = LayoutAxis.fixed(rowHeight)};
			var semantics = new Semantics(AccessibilityRole.Row) {
				rowCount = rowCount,
				columnCount = columnCount,
				rowIndex = rowIndex
			};
			var rowModifier = new haxeon.ui.core.RootModifier();
			rowModifier.semantics = semantics;
			return context.build(new Row(children, style), rowModifier);
		}
	}
}

private class VirtualGridCell implements View {
	static final SlotKey = new Key("cell");

	final child:View;
	final rowCount:Int;
	final columnCount:Int;
	final rowIndex:Int;
	final columnIndex:Int;
	final rowHeight:Float;
	final columnWidth:Float;
	final onCellActivate:Null<Int->Int->Void>;
	final cellSelected:Null<Int->Int->Bool>;
	final onCellKeyDown:Null<Int->Int->NodeId->UiEvent->Void>;
	final onCellBuilt:Null<Int->Int->NodeId->Void>;

	public function new(child:View,
			rowCount:Int,
			columnCount:Int,
			rowHeight:Float,
			columnWidth:Float,
			rowIndex:Int,
			columnIndex:Int,
			onCellActivate:Null<Int->Int->Void>,
			cellSelected:Null<Int->Int->Bool>,
			onCellKeyDown:Null<Int->Int->NodeId->UiEvent->Void>,
			onCellBuilt:Null<Int->Int->NodeId->Void>) {
		this.child = child;
		this.rowCount = rowCount;
		this.columnCount = columnCount;
		this.rowIndex = rowIndex;
		this.columnIndex = columnIndex;
		this.rowHeight = rowHeight;
		this.columnWidth = columnWidth;
		this.onCellActivate = onCellActivate;
		this.cellSelected = cellSelected;
		this.onCellKeyDown = onCellKeyDown;
		this.onCellBuilt = onCellBuilt;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var style = new LayoutStyle {width = LayoutAxis.fixed(columnWidth), height = LayoutAxis.fixed(rowHeight)};
			var node = context.createNode(context.rootId("grid-cell"), LayoutVisualKind.Box, style);
			node.focusable = onCellActivate != null || onCellKeyDown != null;
			var semantics = new Semantics(AccessibilityRole.Cell) {
				rowCount = rowCount,
				columnCount = columnCount,
				rowIndex = rowIndex,
				columnIndex = columnIndex
			};
			if (cellSelected != null
				&& cellSelected(rowIndex, columnIndex)) semantics.states |= AccessibilityState.Selected;
			if (onCellActivate != null) {
				var callback:Int->Int->Void = cast onCellActivate;
				semantics.actions = AccessibilityAction.Activate;
				var activate = (event:UiEvent) -> {
					callback(rowIndex, columnIndex);
				};
				node.onActivate(activate);
			}
			if (onCellKeyDown != null) {
				var keyCallback:Int->Int->NodeId->UiEvent->Void = cast onCellKeyDown;
				node.on(UiEventKind.KeyDown, (event:UiEvent) -> {
					keyCallback(rowIndex, columnIndex, node.id, event);
				});
			}
			if (onCellBuilt != null) {
				var builtCallback:Int->Int->NodeId->Void = cast onCellBuilt;
				builtCallback(rowIndex, columnIndex, node.id);
			}
			node.semantics = semantics;
			node.add(context.buildKeyed(new Key("content"), child));
			return node;
		});
	}
}

/** A grid's rows, as its window asks for them. */
private class GridRows implements VirtualRows {
	final grid:VirtualGrid;
	final state:VirtualGridState;
	final controller:ScrollController;

	public function new(grid:VirtualGrid, state:VirtualGridState, controller:ScrollController) {
		this.grid = grid;
		this.state = state;
		this.controller = controller;
	}

	public function measureRows(context:BuildContext, range:VirtualRange):Void
		@:privateAccess grid.measureRows(state, controller, range);

	public function rowKey(index:Int):String return Std.string(index);

	public function rowView(index:Int, scopeKey:String):View return @:privateAccess grid.rowView(state, index);
}

/**
 * The state of one mounted `VirtualGrid` (ADR 0044): its own scroll position, used when the caller gives none, and the
 * columns its rows show, as its window last measured them.
 */
class VirtualGridState {
	internal final scroll:ScrollController = new ScrollController();
	/** Counts the grid's builds: a window over an earlier one describes its rows again. */
	internal var generation:Int = 0;
	internal var firstColumn:Int = 0;
	internal var lastColumn:Int = 0;
	internal var beforeWidth:Float = 0.0;
	internal var afterWidth:Float = 0.0;
	internal var contentWidth:Float = 0.0;

	internal function new() {}
}

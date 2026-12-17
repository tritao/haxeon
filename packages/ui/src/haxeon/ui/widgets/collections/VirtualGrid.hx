package haxeon.ui.widgets.collections;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.State;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.layout.Spacer;

import haxeon.ui.widgets.collections.VirtualViewport;
import haxeon.ui.widgets.collections.VirtualWindow;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRange;
import haxeon.ui.widgets.collections.VirtualWindow.VirtualRows;
/** Fixed-row virtual grid with optional variable-width columns. */
class VirtualGrid implements Component {
	/**
	 * Identifies the grid among its siblings, so its scroll position and selection survive rebuilds: required, and
	 * never empty.
	 */
	public final key:String;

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

	/** The scroll position, which a caller can share to read or move it. */
	public var controller(get, never):ScrollController;
	var controllerValue:Null<ScrollController>;
	final suppliedController:Bool;

	function get_controller():ScrollController {
		var current = controllerValue;
		if (current == null) {
			current = makeController();
			controllerValue = current;
		}
		return current;
	}

	function makeController():ScrollController {
		var result = new ScrollController();
		result.seedViewport(viewportStyle.width.sizing == LayoutSizing.Fixed ? viewportStyle.width.value : 0.0,
			viewportStyle.height.sizing == LayoutSizing.Fixed ? viewportStyle.height.value : 0.0);
		return result;
	}

	/** The index of the first item built in the last frame: the first visible one, less the overscan. */
	public var materializedFirst(default, null):Int;

	/** The index after the last item built in the last frame. */
	public var materializedLast(default, null):Int;

	/** Counts the grid's builds: a window over an earlier one describes its rows again. */
	var generation = 0;
	/** The columns the rows show, as the window last measured them. */
	var firstColumn = 0;
	var lastColumn = 0;
	var beforeWidth = 0.0;
	var afterWidth = 0.0;
	var contentWidth = 0.0;
	final cellBuilder:Int->Int->View;
	final keyForCell:Null<Int->Int->String>;
	final onCellActivate:Null<Int->Int->Void>;
	final cellSelected:Null<Int->Int->Bool>;
	final onCellKeyDown:Null<Int->Int->WidgetId->UiEvent->Void>;
	final onCellBuilt:Null<Int->Int->WidgetId->Void>;
	final columnWidths:Null<Array<Float>>;
	final fallbackViewportWidth:Float;
	final fallbackViewportHeight:Float;

	/**
	 * A grid of `rowCount` by `columnCount` cells, `cellBuilder` building each visible one. Throws when `key` is
	 * empty.
	 */
	public function new(key:String,
			rowCount:Int,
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
			?onCellKeyDown:Int->Int->WidgetId->UiEvent->Void,
			?onCellBuilt:Int->Int->WidgetId->Void,
			?columnWidths:Array<Float>,
			?virtualization:VirtualizationPolicy) {
		if (key == null || key.isEmpty() || rowCount < 0
			|| columnCount < 0 || rowHeight <= 0.0 || columnWidth <= 0.0 || !finite(rowHeight) || !finite(columnWidth)
			|| cellBuilder == null || viewportWidth <= 0.0 || viewportHeight <= 0.0 || !finite(viewportWidth)
			|| !finite(viewportHeight))
			throw new Exception("VirtualGrid requires stable keys, valid dimensions, and a cell builder");
		this.key = key;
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
		materializedFirst = 0;
		materializedLast = 0;
		this.viewportStyle = viewportStyle == null ? defaultViewportStyle(viewportWidth,
			viewportHeight) : viewportStyle;
		this.suppliedController = controller != null;
		this.controllerValue = controller;
		if (controller != null)
			controller.seedViewport(this.viewportStyle.width.sizing == LayoutSizing.Fixed
				? this.viewportStyle.width.value : 0.0,
				this.viewportStyle.height.sizing == LayoutSizing.Fixed ? this.viewportStyle.height.value : 0.0);
		this.fallbackViewportWidth = viewportWidth;
		this.fallbackViewportHeight = viewportHeight;
	}

	public function scopeKey():String return key;

	/** One instance is one grid: what it shows changes only through the state and controller its body reads. */
	public function inputsEqual(previous:View):Bool return previous == this;


	public function body(context:BuildContext):ViewRoot {
		if (!suppliedController) {
			var existing = controllerValue;
			var stateId = context.id("scroll-state");
			var stored:State<ScrollController> = context.lazyState(stateId,
				() -> existing != null ? existing : makeController());
			controllerValue = stored.value;
		}
		generation++;
		// The window is a scope of its own, the one part that reads the offset: a scroll runs it alone.
		var scroll = new ScrollView("viewport", new VirtualWindow(new GridRows(this), generation), viewportStyle,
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
		var viewport = context.withScope(new Key("scroll-view"), () -> scroll.build(context));
		root.add(viewport);
		return root;
	}

	/** The rows and columns the offset and viewport need, with spacers for the rest of the grid. */
	function measureRows(context:BuildContext, range:VirtualRange):Void {
		var controller = this.controller;
		// Virtual content is built for where the offset is: a scroll runs it again.
		controller.follow();
		var viewportWidth = controller.viewportWidth > 0.0 ? controller.viewportWidth
			: (viewportStyle.width.sizing == LayoutSizing.Fixed
			? viewportStyle.width.value : fallbackViewportWidth);
		var viewportHeight = controller.viewportHeight > 0.0 ? controller.viewportHeight
			: (viewportStyle.height.sizing == LayoutSizing.Fixed
			? viewportStyle.height.value : fallbackViewportHeight);
		var rowWindow = virtualization.fixed(rowCount, rowHeight, viewportHeight, controller.offsetY);
		materializedFirst = rowWindow.first;
		materializedLast = rowWindow.last;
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
		range.rowsChanged = first != firstColumn || last != lastColumn || before != beforeWidth
			|| after != afterWidth || width != contentWidth;
		firstColumn = first;
		lastColumn = last;
		beforeWidth = before;
		afterWidth = after;
		contentWidth = width;
		var shown = rowWindow.count > 0 && last > first;
		range.first = shown ? rowWindow.first : 0;
		range.last = shown ? rowWindow.last : 0;
		range.before = shown ? rowWindow.first * rowHeight : 0.0;
		range.after = shown ? (rowCount - rowWindow.last) * rowHeight : 0.0;
		range.contentStyle = new LayoutStyle {
			width = LayoutAxis.fixed(contentWidth),
			height = LayoutAxis.fixed(rowCount * rowHeight)
		};
	}

	function rowView(row:Int):View
		return new VirtualGridRow("row", row, rowCount, columnCount, rowHeight, columnWidth, columnWidths, firstColumn,
			lastColumn, beforeWidth, afterWidth, contentWidth, cellBuilder, keyForCell, onCellActivate, cellSelected,
			onCellKeyDown, onCellBuilt);

	static function defaultViewportStyle(width:Float, height:Float):LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.fixed(width), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

private class VirtualGridRow implements Component {
	final key:String;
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
	final onCellKeyDown:Null<Int->Int->WidgetId->UiEvent->Void>;
	final onCellBuilt:Null<Int->Int->WidgetId->Void>;

	public function new(key:String,
			rowIndex:Int,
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
			onCellKeyDown:Null<Int->Int->WidgetId->UiEvent->Void>,
			onCellBuilt:Null<Int->Int->WidgetId->Void>) {
		this.key = key;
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
	public function scopeKey():String return key;

	public function body(context:BuildContext):ViewRoot {
		{
			var children:Array<KeyedView> = [];
			children.push(new KeyedView("before",
				new Spacer("before-spacer", LayoutAxis.fixed(beforeWidth), LayoutAxis.grow())));
			for (column in firstColumn...lastColumn) {
				var cellKey = keyForCell == null ? '$rowIndex:$column' : keyForCell(rowIndex, column);
				if (cellKey == null
					|| cellKey.isEmpty()) throw new Exception('VirtualGrid cell $rowIndex,$column has an empty key');
				var cell = cellBuilder(rowIndex, column);
				if (cell == null) throw new Exception('VirtualGrid cell builder returned null for $rowIndex,$column');
				var cellWidth = columnWidths == null ? columnWidth : columnWidths[column];
				children.push(new KeyedView('cell:$cellKey',
					new VirtualGridCell("cell",
					cell,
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
			children.push(new KeyedView("after",
				new Spacer("after-spacer", LayoutAxis.fixed(afterWidth), LayoutAxis.grow())));
			var style = new LayoutStyle {width = LayoutAxis.fixed(contentWidth), height = LayoutAxis.fixed(rowHeight)};
			var semantics = new Semantics(AccessibilityRole.Row) {
				rowCount = rowCount,
				columnCount = columnCount,
				rowIndex = rowIndex
			};
			var rowModifier = new haxeon.ui.core.RootModifier();
			rowModifier.semantics = semantics;
			return context.build(new Row("row", children, style), rowModifier);
		}
	}
}

private class VirtualGridCell implements View {
	final key:String;
	final child:View;
	final rowCount:Int;
	final columnCount:Int;
	final rowIndex:Int;
	final columnIndex:Int;
	final rowHeight:Float;
	final columnWidth:Float;
	final onCellActivate:Null<Int->Int->Void>;
	final cellSelected:Null<Int->Int->Bool>;
	final onCellKeyDown:Null<Int->Int->WidgetId->UiEvent->Void>;
	final onCellBuilt:Null<Int->Int->WidgetId->Void>;

	public function new(key:String,
			child:View,
			rowCount:Int,
			columnCount:Int,
			rowHeight:Float,
			columnWidth:Float,
			rowIndex:Int,
			columnIndex:Int,
			onCellActivate:Null<Int->Int->Void>,
			cellSelected:Null<Int->Int->Bool>,
			onCellKeyDown:Null<Int->Int->WidgetId->UiEvent->Void>,
			onCellBuilt:Null<Int->Int->WidgetId->Void>) {
		this.key = key;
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
		return context.withScope(new Key(key), () -> {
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
				var keyCallback:Int->Int->WidgetId->UiEvent->Void = cast onCellKeyDown;
				node.on(UiEventKind.KeyDown, (event:UiEvent) -> {
					keyCallback(rowIndex, columnIndex, node.id, event);
				});
			}
			if (onCellBuilt != null) {
				var builtCallback:Int->Int->WidgetId->Void = cast onCellBuilt;
				builtCallback(rowIndex, columnIndex, node.id);
			}
			node.semantics = semantics;
			node.add(context.withScope(new Key("content"), () -> child.build(context)));
			return node;
		});
	}
}

/** A grid's rows, as its window asks for them. */
private class GridRows implements VirtualRows {
	final grid:VirtualGrid;

	public function new(grid:VirtualGrid) this.grid = grid;

	public function measureRows(context:BuildContext, range:VirtualRange):Void
		@:privateAccess grid.measureRows(context, range);

	public function rowKey(index:Int):String return Std.string(index);

	public function rowView(index:Int, scopeKey:String):View return @:privateAccess grid.rowView(index);
}

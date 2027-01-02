package haxeon.ui.widgets.collections;

import haxeon.ui.core.Builder;
import haxeon.ui.core.Child;
import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;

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
	static final SlotKey = Key("virtual-grid");

	/** The kind of component it is, "virtual-grid". */
	public static final Kind = StyleType("virtual-grid");

	/** The style type of each grid cell, "virtual-grid-cell". */
	public static final CellType = StyleType("virtual-grid-cell");

	/** The theme's rules for grid cells, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.border(CellType, \ThemeTokens.focusRing, 1.0, null, StyleState.FocusVisible)
	];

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
	public final controller:Null<Shared<ScrollController>>;

	final cellBuilder:Builder<(Int, Int) -> View>;
	final keyForCell:Null<Builder<(Int, Int) -> String>>;
	final onCellActivate:Null<Handler<(Int, Int) -> Void>>;
	final cellSelected:Null<Builder<(Int, Int) -> Bool>>;
	final onCellKeyDown:Null<Handler<(Int, Int, NodeId, UiEvent) -> Void>>;
	final onCellBuilt:Null<Handler<(Int, Int, NodeId) -> Void>>;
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
			escaping cellBuilder:(Int, Int) -> View,
			?viewportStyle:LayoutStyle,
			?keyForCell:(Int, Int) -> String,
			?controller:ScrollController,
			viewportWidth:Float = 320.0,
			viewportHeight:Float = 240.0,
			?onCellActivate:(Int, Int) -> Void,
			?cellSelected:(Int, Int) -> Bool,
			?onCellKeyDown:(Int, Int, NodeId, UiEvent) -> Void,
			?onCellBuilt:(Int, Int, NodeId) -> Void,
			?columnWidths:Array<Float>,
			?virtualization:VirtualizationPolicy) {
		if (rowCount < 0
			|| columnCount < 0 || rowHeight <= 0.0 || columnWidth <= 0.0 || !finite(rowHeight) || !finite(columnWidth)
			|| cellBuilder == null || viewportWidth <= 0.0 || viewportHeight <= 0.0 || !finite(viewportWidth)
			|| !finite(viewportHeight)) {
			throw Exception("VirtualGrid requires stable keys, valid dimensions, and a cell builder");
		}
		this.rowCount = rowCount;
		this.columnCount = columnCount;
		this.rowHeight = rowHeight;
		this.columnWidth = columnWidth;
		this.cellBuilder = Builder(cellBuilder);
		this.keyForCell = keyForCell == null ? null : Builder(keyForCell);
		this.onCellActivate = onCellActivate == null ? null : Handler(onCellActivate);
		this.cellSelected = cellSelected == null ? null : Builder(cellSelected);
		this.onCellKeyDown = onCellKeyDown == null ? null : Handler(onCellKeyDown);
		this.onCellBuilt = onCellBuilt == null ? null : Handler(onCellBuilt);
		if (columnWidths != null
			&& columnWidths.length != columnCount) {
			throw Exception("VirtualGrid column extents must match the column count");
		}
		if (columnWidths != null) {
			for (width in columnWidths) {
				if (width <= 0.0
					|| !finite(width)) {
					throw Exception("VirtualGrid column extents must be finite and positive");
				}
			}
		}
		this.columnWidths = columnWidths?.copy();
		this.virtualization = virtualization ?? VirtualizationPolicy();
		this.viewportStyle = viewportStyle ?? defaultViewportStyle(viewportWidth,
			viewportHeight);
		this.controller = controller == null ? null : Shared(controller);
		this.fallbackViewportWidth = viewportWidth;
		this.fallbackViewportHeight = viewportHeight;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):VirtualGridState
		return VirtualGridState();

	public function body(context:BuildContext, state:VirtualGridState):ViewRoot {
		var controller = this.controller?.value ?? state.scroll;
		controller.seedViewport(viewportStyle.width.sizing == LayoutSizing.Fixed ? viewportStyle.width.value : 0.0,
			viewportStyle.height.sizing == LayoutSizing.Fixed ? viewportStyle.height.value : 0.0);
		state.generation++;
		// The window is a scope of its own, the one part that reads the offset: a scroll runs it alone.
		var scroll = ScrollView(VirtualWindow(GridRows(this, state, controller), state.generation),
			viewportStyle,
			ScrollAxis.Both, controller);
		var root = context.createNode(context.rootId("grid"), LayoutVisualKind.Box);
		var rootStyle = root.style;
		rootStyle.width = viewportStyle.width;
		rootStyle.height = viewportStyle.height;
		root.style = rootStyle;
		var semantics = Semantics(AccessibilityRole.Grid, setSize: rowCount * columnCount, rowCount:,
			columnCount:);
		root.semantics = semantics;
		var viewport = context.buildKeyed(Key("scroll-view"), scroll);
		root.add(viewport);
		return root;
	}

	/** The rows and columns the offset and viewport need, with spacers for the rest of the grid. */
	internal function measureRows(state:VirtualGridState, controller:ScrollController, range:VirtualRange):Void {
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
		range.contentStyle = LayoutStyle {
			width = LayoutAxis.fixed(width),
			height = LayoutAxis.fixed(rowCount * rowHeight)
		};
	}

	/** Row `row`, holding the grid's callbacks. */
	internal function rowView(state:VirtualGridState, row:Int):View
		return VirtualGridRow(row, rowCount, columnCount, rowHeight, columnWidth, columnWidths,
			state.firstColumn, state.lastColumn, state.beforeWidth, state.afterWidth, state.contentWidth, cellBuilder,
			keyForCell, onCellActivate, cellSelected, onCellKeyDown, onCellBuilt);

	static function defaultViewportStyle(width:Float, height:Float):LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.fixed(width), height = LayoutAxis.fixed(height)};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

private struct VirtualGridRow implements Component implements Equatable {
	/** The kind of component it is, "virtual-grid-row". */
	public static final Kind = StyleType("virtual-grid-row");

	public function new(final rowIndex:Int,
			final rowCount:Int,
			final columnCount:Int,
			final rowHeight:Float,
			final columnWidth:Float,
			final columnWidths:Null<Array<Float>>,
			final firstColumn:Int,
			final lastColumn:Int,
			final beforeWidth:Float,
			final afterWidth:Float,
			final contentWidth:Float,
			final cellBuilder:Builder<(Int, Int) -> View>,
			final keyForCell:Null<Builder<(Int, Int) -> String>>,
			final onCellActivate:Null<Handler<(Int, Int) -> Void>>,
			final cellSelected:Null<Builder<(Int, Int) -> Bool>>,
			final onCellKeyDown:Null<Handler<(Int, Int, NodeId, UiEvent) -> Void>>,
			final onCellBuilt:Null<Handler<(Int, Int, NodeId) -> Void>>) {}

	/** A row is a component, so what its cells read runs it again alone. */
	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot {
		{
			var children:Array<Keyed> = [];
			children.push(Keyed("before",
				Spacer(LayoutAxis.fixed(beforeWidth), LayoutAxis.grow())));
			for (column in firstColumn...lastColumn) {
				var cellKey = keyForCell == null ? '$rowIndex:$column' : keyForCell.call(rowIndex, column);
				if (cellKey == null
					|| cellKey.isEmpty()) {
					throw Exception('VirtualGrid cell $rowIndex,$column has an empty key');
				}
				var cell = cellBuilder.call(rowIndex, column);
				if (cell == null) throw Exception('VirtualGrid cell builder returned null for $rowIndex,$column');
				var cellWidth = columnWidths == null ? columnWidth : columnWidths[column];
				children.push(Keyed('cell:$cellKey',
					VirtualGridCell(cell,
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
			children.push(Keyed("after",
				Spacer(LayoutAxis.fixed(afterWidth), LayoutAxis.grow())));
			var style = LayoutStyle {width = LayoutAxis.fixed(contentWidth), height = LayoutAxis.fixed(rowHeight)};
			var semantics = Semantics(AccessibilityRole.Row, rowCount:, columnCount:,
				rowIndex:);
			var rowModifier = haxeon.ui.core.RootModifier();
			rowModifier.semantics = semantics;
			return context.build(Row(children, style), rowModifier);
		}
	}
}

private struct VirtualGridCell implements View implements Equatable {
	static final SlotKey = Key("cell");

	final child:Child;

	public function new(child:View,
			final rowCount:Int,
			final columnCount:Int,
			final rowHeight:Float,
			final columnWidth:Float,
			final rowIndex:Int,
			final columnIndex:Int,
			final onCellActivate:Null<Handler<(Int, Int) -> Void>>,
			final cellSelected:Null<Builder<(Int, Int) -> Bool>>,
			final onCellKeyDown:Null<Handler<(Int, Int, NodeId, UiEvent) -> Void>>,
			final onCellBuilt:Null<Handler<(Int, Int, NodeId) -> Void>>)
		this.child = Child(child);

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var id = context.rootId("grid-cell");
			var focusable = onCellActivate != null || onCellKeyDown != null;
			var style = LayoutStyle {width = LayoutAxis.fixed(columnWidth), height = LayoutAxis.fixed(rowHeight)};
			var selected = cellSelected != null && cellSelected.call(rowIndex, columnIndex);
			var node:RenderNode;
			var computed:Null<haxeon.ui.style.ComputedStyle> = null;
			if (focusable) {
				var identity = StyleIdentity(VirtualGrid.CellType);
				var authored = selected ? StyleState.Selected : StyleState.empty();
				var resolved = context.resolveStyledLocal(id, identity, style, authored);
				computed = resolved;
				node = context.createResolvedNodeFromBox(id, LayoutVisualKind.Box, resolved.toNodeStyleBox());
				context.applyStyledFlags(node, identity, resolved, authored);
			} else {
				node = context.createNode(id, LayoutVisualKind.Box, style);
			}
			node.focusable = focusable;
			var semantics = Semantics(AccessibilityRole.Cell,
				states: selected ? AccessibilityState.Selected : AccessibilityState.empty(),
				actions: onCellActivate != null ? AccessibilityAction.Activate : AccessibilityAction.empty(), rowCount:,
				columnCount:, rowIndex:, columnIndex:);
			if (onCellActivate != null) {
				final activated:Handler<(Int, Int) -> Void> = onCellActivate;
				node.onActivate((_:UiEvent) -> activated.call(rowIndex, columnIndex));
			}
			if (onCellKeyDown != null) {
				final keyed:Handler<(Int, Int, NodeId, UiEvent) -> Void> = onCellKeyDown;
				node.on(UiEventKind.KeyDown, (event:UiEvent) -> keyed.call(rowIndex, columnIndex, node.id, event));
			}
			onCellBuilt?.call(rowIndex, columnIndex, node.id);
			node.semantics = semantics;
			node.add(context.buildKeyed(Key("content"), child.view));
			if (focusable && computed != null) {
				var borderWidth = computed.getNumber(StyleProperty.BorderWidth);
				var borderColor = computed.getColor(StyleProperty.BorderColor);
				if (borderWidth > 0.0 && borderColor.alpha > 0.0) {
					var ring = context.createNode(context.rootId("grid-cell-focus-ring"), LayoutVisualKind.Custom,
						LayoutStyle {
							positioning = LayoutPositioning.Absolute,
							width = LayoutAxis.grow(),
							height = LayoutAxis.grow()
						});
					ring.hitTestSelf = false;
					ring.onPaint((canvas, geometry) -> {
						canvas.drawRectBorder(haxeon.ui.Rect(0.0, 0.0, geometry.width, geometry.height), borderWidth,
							borderColor);
					});
					node.add(ring);
				}
			}
			return node;
		});
	}
}

/** A grid's rows, as its window asks for them. */
private class GridRows implements VirtualRows {

	public function new(final grid:VirtualGrid, final state:VirtualGridState, final controller:ScrollController) {}

	public function measureRows(context:BuildContext, range:VirtualRange):Void
		grid.measureRows(state, controller, range);

	public function rowKey(index:Int):String return '$index';

	public function rowView(index:Int, scopeKey:String):View return grid.rowView(state, index);
}

/**
 * The state of one mounted `VirtualGrid` (ADR 0044): its own scroll position, used when the caller gives none, and the
 * columns its rows show, as its window last measured them.
 */
class VirtualGridState {
	internal final scroll:ScrollController = ScrollController();
	/** Counts the grid's builds: a window over an earlier one describes its rows again. */
	internal var generation:Int = 0;
	internal var firstColumn:Int = 0;
	internal var lastColumn:Int = 0;
	internal var beforeWidth:Float = 0.0;
	internal var afterWidth:Float = 0.0;
	internal var contentWidth:Float = 0.0;

	internal function new() {}
}

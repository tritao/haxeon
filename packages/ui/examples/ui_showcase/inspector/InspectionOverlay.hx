package inspector;

import UiExplorer;
import haxeon.ui.Canvas;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Point;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.HitTest;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Shared;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiInspector;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.WidgetId;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.CanvasView;
import haxeon.ui.widgets.layout.Stack;

/** Pointer selection, focus tracking, and clipped render-node highlighting. */
class InspectionOverlay {
	/** Adds the highlight layer while the inspector is open: the root reads only that, the layer the node it shows. */
	public static function addHighlight(explorer:UiExplorer, layers:Array<StackChild>):Void {
		if (!explorer.state.inspector.open) return;
		layers.push(new StackChild("inspector-highlight-layer", new InspectionHighlight(explorer), 0.0, 0.0, 32767));
	}

	/** The highlight of the hovered node, else the selected one; it draws nothing when there is neither. */
	public static function highlight(explorer:UiExplorer):CanvasView {
		var highlightId = explorer.state.inspector.hoveredNodeId
			!= 0 ? explorer.state.inspector.hoveredNodeId : explorer.state.inspector.selectedNodeId;
		var style = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return new CanvasView((canvas, overlayGeometry) -> {
			if (highlightId == 0) return;
			var root = explorer.context.root;
			var node = root == null ? null : root.find(new WidgetId(highlightId));
			drawHighlight(canvas, node == null ? null : node.resolved, overlayGeometry);
		}, style, null, false);
	}

	/**
	 * The handlers the explorer's root takes while the inspector picks: the node under the pointer is previewed, a click
	 * selects it. Built with the root (ExplorerRoot), so they live as long as it does; null when not picking.
	 */
	public static function pickingModifier(explorer:UiExplorer):Null<RootModifier> {
		if (!explorer.state.inspector.picking)
			return null;
		return new RootModifier().on(UiEventKind.PointerMove, event -> updateHoveredAt(explorer, event.x, event.y))
			.on(UiEventKind.HoverEnter, event -> updateHoveredAt(explorer, event.x, event.y))
			.on(UiEventKind.HoverLeave, event -> updateHoveredAt(explorer, event.x, event.y))
			.on(UiEventKind.PointerDown, event -> {
				if (isPreviewPoint(explorer, event.x, event.y)) {
					var selected = inspectionTargetId(explorer, event.target);
					if (selected != 0) {
						explorer.state.inspector.selectedNodeId = selected;
						explorer.state.inspector.hoveredNodeId = 0;
						explorer.state.inspector.picking = false;
						event.preventDefault();
						event.stopPropagation();
					}
				}
			}, UiEventPhase.Capture);
	}

	/** The node the pointer is over now, as picking previews it: where picking starts. */
	public static function pointerTarget(explorer:UiExplorer):Int {
		var hovered = explorer.context.events.hoveredId();
		return hovered == null ? 0 : inspectionTargetId(explorer, hovered);
	}

	static function updateHoveredAt(explorer:UiExplorer, x:Float, y:Float):Void {
		if (!isPreviewPoint(explorer, x, y) || explorer.context.root == null) {
			explorer.state.inspector.hoveredNodeId = 0;
			return;
		}
		var path = explorer.context.events.hitTestPath(x, y);
		explorer.state.inspector.hoveredNodeId = path.length == 0 ? 0 : inspectionPathTargetId(path);
	}

	static function inspectionTargetId(explorer:UiExplorer, id:WidgetId):Int {
		var root = explorer.context.root;
		if (root == null) return 0;
		return inspectionPathTargetId(HitTest.pathTo(root.find(id)));
	}

	static function inspectionPathTargetId(path:Array<RenderNode>):Int {
		if (path.length == 0) return 0;
		var id = path[path.length - 1].id;
		var semantic:Null<WidgetId> = null;
		var index = path.length - 1;
		while (index >= 0) {
			var node = path[index];
			if (node.semantics != null && semantic == null) semantic = node.id;
			if (node.focusable) return node.id.value;
			index--;
		}
		return semantic == null ? id.value : semantic.value;
	}

	static function isPreviewPoint(explorer:UiExplorer, x:Float, y:Float):Bool {
		var sidebar = explorer.width < 760.0 ? 176.0 : 212.0;
		var inspectorWidth = explorer.state.inspector.open && explorer.width >= 880.0 ? 270.0 : 0.0;
		return y >= 66.0 && x >= sidebar && x < explorer.width - inspectorWidth;
	}

	/** Whether the center of where `node` was placed is in the preview, as `isRecordInPreview` asks of a snapshot. */
	public static function isNodeInPreview(explorer:UiExplorer, node:RenderNode):Bool {
		var placed = node.resolved;
		if (placed == null)
			return false;
		var bounds = placed.bounds();
		return isPreviewPoint(explorer, bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5);
	}

	public static function isRecordInPreview(explorer:UiExplorer, record:UiNodeSnapshot):Bool {
		var centerX = record.bounds.x + record.bounds.width * 0.5;
		var centerY = record.bounds.y + record.bounds.height * 0.5;
		return isPreviewPoint(explorer, centerX, centerY);
	}

	static function drawHighlight(canvas:Canvas, geometry:Null<ResolvedLayoutItem>, overlay:ResolvedLayoutItem):Void {
		if (geometry == null || overlay == null || geometry.width <= 0.0 || geometry.height <= 0.0) return;
		var viewportBounds = geometry.viewportBounds();
		var left = viewportBounds.x.max(geometry.clipBounds.x);
		var top = viewportBounds.y.max(geometry.clipBounds.y);
		var right = (viewportBounds.x + viewportBounds.width).min(geometry.clipBounds.x + geometry.clipBounds.width);
		var bottom = (viewportBounds.y + viewportBounds.height).min(geometry.clipBounds.y + geometry.clipBounds.height);
		if (right <= left || bottom <= top) return;
		var topLeft = overlay.viewportToLocal(new Point(left, top));
		var topRight = overlay.viewportToLocal(new Point(right, top));
		var bottomLeft = overlay.viewportToLocal(new Point(left, bottom));
		var bottomRight = overlay.viewportToLocal(new Point(right, bottom));
		left = topLeft.x.min(topRight.x).min(bottomLeft.x.min(bottomRight.x));
		top = topLeft.y.min(topRight.y).min(bottomLeft.y.min(bottomRight.y));
		right = topLeft.x.max(topRight.x).max(bottomLeft.x.max(bottomRight.x));
		bottom = topLeft.y.max(topRight.y).max(bottomLeft.y.max(bottomRight.y));
		var edge = ((right - left) * 0.5).min((bottom - top) * 0.5).min(2.0);
		var outline = UiExplorer.color(0.29, 0.92, 0.72, 0.95);
		canvas.fillRectIfPositive(new Rect(left, top, right - left, edge), outline);
		canvas.fillRectIfPositive(new Rect(left, bottom - edge, right - left, edge), outline);
		canvas.fillRectIfPositive(new Rect(left, top + edge, edge, (bottom - top - 2.0 * edge).max(0.0)), outline);
		canvas.fillRectIfPositive(new Rect(right - edge, top + edge, edge, (bottom - top - 2.0 * edge).max(0.0)),
			outline);
	}

	public static function findSnapshot(records:Array<UiNodeSnapshot>, id:Int):Null<UiNodeSnapshot> {
		if (id == 0) return null;
		for (record in records) if (record.id == id) return record;
		return null;
	}
}

/** The inspector's highlight as a component of its own: hovering builds it again, not the explorer's root. */
struct InspectionHighlight implements Component implements Equatable {
	public static final Kind = new StyleType("inspector-highlight");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = new Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot
		return InspectionOverlay.highlight(explorer.value).build(context);
}

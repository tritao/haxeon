package haxeon.ui.plotting;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Path;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Stateful;
import haxeon.ui.plotting.PlotModel;
import haxeon.ui.semantics.Semantics;

/** Retained Canvas plot for telemetry, graphs, and simulation diagnostics. */
struct PlotView implements Stateful<PlotPaintWatch> implements Equatable {
	/** The style type of PlotView's nodes, "plot". */
	public static final Kind = StyleType("plot");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The series plotted and their ranges. */
	public final model:Shared<PlotModel>;

	/** The plot's box. */
	public final style:LayoutStyle;

	/** Its colors, grid and padding. */
	public final appearance:PlotAppearance;

	/** Whether the plot takes pointer input. */
	public final enabled:Bool;

	/** Its accessible name; without one, assistive technology skips it. */
	public final label:Null<String>;

	/** A plot of `model`, drawn with `appearance` or the standard one. Throws when there is no model. */
	public function new(model:PlotModel, ?style:LayoutStyle, ?label:String, enabled:Bool = true, ?styleId:String,
			?appearance:PlotAppearance) {
		this.styleId = styleId;
		if (model == null) throw Exception("Plots require model");
		this.model = Shared(model);
		this.style = defaultStyle().overriddenBy(style);
		this.appearance = appearance ?? PlotAppearance.standard();
		this.label = label ?? "Plot";
		this.enabled = enabled;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):PlotPaintWatch
		return PlotPaintWatch(model.value);

	public function body(context:BuildContext, watch:PlotPaintWatch):ViewRoot {
		var nodeId = context.rootId("plot");
		var identity = StyleIdentity(Kind, styleId);
		var computed = context.resolveStyled(nodeId, identity, style);
		var node = context.createResolvedNode(nodeId, LayoutVisualKind.Custom, computed.toNodeStyle());
		context.applyStyled(node, identity, computed);
		node.enabled = enabled;
		node.hitTestSelf = enabled;
		node.cachePolicy = CachePolicy.Raster;
		node.semantics = Semantics(AccessibilityRole.Group, label ?? "Plot");
		watch.update(model.value, node);
		node.onPaint((canvas, geometry) -> paint(canvas, geometry));
		return node;
	}

	function paint(canvas:Canvas, geometry:ResolvedLayoutItem):Void {
		var model = this.model.value, padding = appearance.padding;
		canvas.fillRect(Rect(0.0, 0.0, geometry.width, geometry.height), appearance.background);
		var range = model.range();
		if (range == null || geometry.width <= padding * 2.0 || geometry.height <= padding * 2.0) return;
		var left = padding;
		var top = padding;
		var width = geometry.width - padding * 2.0;
		var height = geometry.height - padding * 2.0;
		var divisions = appearance.gridDivisions.min(64);
		var grid = PathScratch.begin();
		for (index in 0...(divisions + 1)) {
			var x = left + width * index / divisions;
			var y = top + height * index / divisions;
			grid.moveTo(x, top).lineTo(x, top + height);
			grid.moveTo(left, y).lineTo(left + width, y);
		}
		canvas.strokeTransient(PathScratch.finish(), appearance.gridColor, 1.0, LineCap.Butt, LineJoin.Miter);
		PathScratch.begin().moveTo(left, top).lineTo(left, top + height).lineTo(left + width, top + height);
		canvas.strokeTransient(PathScratch.finish(), appearance.axisColor, 1.0, LineCap.Butt, LineJoin.Miter);

		for (series in model.series()) {
			if (!series.visible) continue;
			var path = PathScratch.begin();
			var started = false;
			// A line needs two distinct points; one point, or all at one pixel, strokes to nothing.
			var firstX = 0.0, firstY = 0.0, spans = false;
			for (index in 0...series.pointCount) {
				var point = series.pointAt(index);
				var px = left + (point.x - range.minimumX) / (range.maximumX - range.minimumX) * width;
				var py = top + height - (point.y - range.minimumY) / (range.maximumY - range.minimumY) * height;
				if (!finite(px) || !finite(py)) continue;
				if (!started) {
					path.moveTo(px, py);
					firstX = px;
					firstY = py;
					started = true;
				} else {
					path.lineTo(px, py);
					spans = spans || px != firstX || py != firstY;
				}
			}
			if (spans) {
				canvas.strokeTransient(PathScratch.finish(), series.color, series.lineWidth, LineCap.Round,
					LineJoin.Round);
			} else {
				path.clear();
			}
		}
	}

	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.stretch(), height = LayoutAxis.stretch()};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;

}

/** How a plot draws its frame: its colors, grid and padding. */
struct PlotAppearance implements Equatable {
	/** The color behind the plot. */
	public final background:Color;

	/** The color of the grid lines. */
	public final gridColor:Color;

	/** The color of the axes. */
	public final axisColor:Color;

	/** How many grid cells each axis is divided into. */
	public final gridDivisions:Int;

	/** Space between the box's edge and the plot area, in logical pixels. */
	public final padding:Float;

	/** Throws when `gridDivisions` is below 1 or `padding` is negative or not finite. */
	public function new(background:Color, gridColor:Color, axisColor:Color, gridDivisions:Int = 8,
			padding:Float = 12.0) {
		if (gridDivisions < 1 || !(padding == padding && padding - padding == 0.0) || padding < 0.0)
			throw Exception("Plot appearance values are invalid");
		this.background = background;
		this.gridColor = gridColor;
		this.axisColor = axisColor;
		this.gridDivisions = gridDivisions;
		this.padding = padding;
	}

	/** Dark, with eight grid cells on each axis. */
	public static function standard():PlotAppearance
		return PlotAppearance(Color.rgba(0.045, 0.05, 0.065, 1.0), Color.rgba(0.18, 0.2, 0.24, 0.8),
			Color.rgba(0.55, 0.58, 0.64, 0.9));
}

/** A plot's state while it is mounted: the effect that repaints it when its model's data changes. */
class PlotPaintWatch implements Disposable {
	var node:Null<RenderNode>;
	final effect:std.reactive.Effect;

	internal function new(var model:PlotModel) {
		effect = std.reactive.Effect(() -> {
			this.model.trackPaintData();
			var current = this.node;
			if (current != null) RenderNode.latest(current).invalidatePaint();
		});
	}

	internal function update(model:PlotModel, node:RenderNode):Void {
		this.node = node;
		if (this.model != model) {
			this.model = model;
			effect.retrack();
		}
	}

	public function dispose():Void effect.dispose();
}

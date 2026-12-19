package haxeon.ui.widgets.controls;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Path;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** The check a selection list marks its selected option with. */
internal class SelectionIndicator {
	/** The check marking a list's selected option. */
	public static function check(color:Color):View
		return new SelectionIndicatorView(color);
}

private class SelectionIndicatorView implements View {
	final color:Color;

	public function new(color:Color) {
		this.color = color;
	}

	public function build(context:BuildContext):ViewRoot {
		var indicator = overlay(context);
		paintCheck(indicator);
		return indicator;
	}

	function paintCheck(indicator:RenderNode):Void {
		var color = this.color;
		indicator.onPaint((canvas, geometry) -> {
			var centerY = geometry.height * 0.5;
			var path = new PathBuilder().moveTo(10.0,
				centerY).lineTo(13.0, centerY + 3.0).lineTo(18.0, centerY - 3.0).build();
			canvas.strokeTransient(path, color, 1.75, LineCap.Round, LineJoin.Round);
		});
	}

	static function overlay(context:BuildContext):RenderNode {
		var style = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			positioning = LayoutPositioning.Absolute,
			zIndex = 2
		};
		var result = context.createNode(context.rootId("selection-indicator"), LayoutVisualKind.Custom, style);
		result.hitTestSelf = false;
		return result;
	}
}

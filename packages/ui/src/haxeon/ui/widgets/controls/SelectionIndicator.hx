package haxeon.ui.widgets.controls;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Path;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** The check a selection list marks its selected option with. */
internal class SelectionIndicator {
	/** The check marking a list's selected option. */
	public static function check(key:String, color:Color):View
		return new SelectionIndicatorView(key, color);
}

private class SelectionIndicatorView implements View {
	final key:String;
	final color:Color;

	public function new(key:String, color:Color) {
		this.key = key;
		this.color = color;
	}

	public function body(context:BuildContext):ViewRoot {
		var indicator = overlay(context, key);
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
		}, "selection-check");
	}

	static function overlay(context:BuildContext, key:String):RenderNode {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		style.positioning = LayoutPositioning.Absolute;
		style.zIndex = 2;
		var result = context.createNode(context.rootId(key), LayoutVisualKind.Custom, style);
		result.hitTestSelf = false;
		return result;
	}
}

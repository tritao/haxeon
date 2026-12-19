package haxeon.canvas;

import nativekit.ffi.NativeKitCanvas;

/** Base class for immutable paint resources. */
class Paint extends CanvasResource {
	function new(value:nkcanvas_resource)
		super(value);
}

/** A uniform RGBA paint. */
class SolidPaint extends Paint {
	@:allow(haxeon.canvas.SolidPaint)
	private function new(value:nkcanvas_resource)
		super(value);

	/** A paint of one color. */
	public static function create(color:Color):SolidPaint {
		var made = NativeKitCanvas.nkcanvas_paint_create_solid(color.nativeValue());
		CanvasResult.check(made.status, "paint.createSolid");
		return new SolidPaint(made.out_paint);
	}
}

/** Immutable linear gradient paint with up to eight color stops. */
class LinearGradientPaint extends Paint {
	@:allow(haxeon.canvas.LinearGradientPaint)
	private function new(value:nkcanvas_resource)
		super(value);

	/** A gradient from (`startX`, `startY`) to (`endX`, `endY`) through `stops`. Throws without two to eight stops. */
	public static function create(startX:Float, startY:Float, endX:Float, endY:Float,
			stops:Array<GradientStop>):LinearGradientPaint {
		if (stops == null || stops.length < 2 || stops.length > NativeKitCanvasConstants.NKCANVAS_GRADIENT_MAX_STOPS)
			throw new Exception("Linear gradients require between two and eight stops");
		var nativeStops:Array<nkcanvas_gradient_stop> = [];
		for (stop in stops) {
			if (stop == null)
				throw new Exception("Linear gradient stops cannot be null");
			nativeStops.push(stop.nativeValue());
		}
		var made = NativeKitCanvas.nkcanvas_paint_create_linear_gradient(startX, startY, endX, endY,
			nativeStops);
		CanvasResult.check(made.status, "paint.createLinearGradient");
		return new LinearGradientPaint(made.out_paint);
	}
}

/** Immutable position and color pair used by a gradient paint. */
class GradientStop {
	/** Where along the gradient it is, from 0 to 1. */
	public final offset:Float;
	/** The color there. */
	public final color:Color;

	/** A stop of `color` at `offset`. */
	public function new(offset:Float, color:Color) {
		if (offset < 0.0 || offset > 1.0)
			throw new Exception("Gradient stop offset must be in the range 0..1");
		this.offset = offset;
		this.color = color;
	}

	@:allow(haxeon.canvas.LinearGradientPaint)
	private function nativeValue():nkcanvas_gradient_stop {
		var result = new nkcanvas_gradient_stop();
		result.set_offset(offset);
		result.set_color(color.nativeValue());
		return result;
	}
}

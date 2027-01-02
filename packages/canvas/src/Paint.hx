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
		return SolidPaint(made.out_paint);
	}
}

/** Immutable linear gradient paint with up to eight color stops. */
class LinearGradientPaint extends Paint {
	// Single-threaded FFI scratch reused across gradient creation calls; cleared before return.
	static final stopScratch = new nkcanvas_gradient_stopBuffer();
	static final colorScratch = new nkcanvas_color();

	@:allow(haxeon.canvas.LinearGradientPaint)
	private function new(value:nkcanvas_resource)
		super(value);

	/** A gradient from (`startX`, `startY`) to (`endX`, `endY`) through `stops`. Throws without two to eight stops. */
	public static function create(startX:Float, startY:Float, endX:Float, endY:Float,
			stops:Array<GradientStop>):LinearGradientPaint {
		if (stops == null || stops.length < 2 || stops.length > NativeKitCanvasConstants.NKCANVAS_GRADIENT_MAX_STOPS)
			throw Exception("Linear gradients require between two and eight stops");
		var count = stops.length;
		stopScratch.resize(count);
		defer stopScratch.clear();
		for (index in 0...count) {
			var stop = stops[index];
			if (stop == null)
				throw Exception("Linear gradient stops cannot be null");
			stopScratch.set_offset(index, stop.offset);
			colorScratch.set_red(stop.color.red);
			colorScratch.set_green(stop.color.green);
			colorScratch.set_blue(stop.color.blue);
			colorScratch.set_alpha(stop.color.alpha);
			stopScratch.set_color(index, colorScratch);
		}
		var made = NativeKitCanvas.nkcanvas_paint_create_linear_gradient_packed(startX, startY, endX, endY,
			stopScratch);
		CanvasResult.check(made.status, "paint.createLinearGradient");
		return LinearGradientPaint(made.out_paint);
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
			throw Exception("Gradient stop offset must be in the range 0..1");
		this.offset = offset;
		this.color = color;
	}
}

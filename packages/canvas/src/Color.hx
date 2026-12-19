package haxeon.canvas;

import haxeon.canvas.Paint.SolidPaint;

import nativekit.ffi.NativeKitCanvas;

/** Immutable normalized RGBA color value. */
struct Color implements Hashable implements Diffable {
	/** The red component, from 0 to 1. */
	public final red:Float;

	/** The green component, from 0 to 1. */
	public final green:Float;

	/** The blue component, from 0 to 1. */
	public final blue:Float;

	/** The opacity, from 0 (transparent) to 1 (opaque). */
	public final alpha:Float;

	function new(red:Float, green:Float, blue:Float, alpha:Float = 1.0) {
		if (red < 0.0 || red > 1.0 || green < 0.0 || green > 1.0 || blue < 0.0 || blue > 1.0 || alpha < 0.0
			|| alpha > 1.0)
			throw new Exception("Color components must be in the range 0..1");
		this.red = red;
		this.green = green;
		this.blue = blue;
		this.alpha = alpha;
	}

	/** Source-over composition, including both colors' transparency. */
	public function compositeOver(background:Color):Color {
		var opacity = alpha + background.alpha * (1 - alpha);
		if (opacity <= 0) return Color.rgba(0, 0, 0, 0);
		var behind = background.alpha * (1 - alpha);
		return Color.rgba((red * alpha + background.red * behind) / opacity,
			(green * alpha + background.green * behind) / opacity,
			(blue * alpha + background.blue * behind) / opacity, opacity);
	}

	/** A color of components from 0 to 1. Throws when one is outside that range. */
	public static function rgba(red:Float, green:Float, blue:Float, alpha:Float = 1.0):Color
		return new Color(red, green, blue, alpha);

	/** A color of components from 0 to 255. */
	public static function fromBytes(red:Int, green:Int, blue:Int, alpha:Int = 255):Color
		return new Color(red / 255.0, green / 255.0, blue / 255.0, alpha / 255.0);

	/** Packs this color into a 32-bit RGBA integer `(r << 24) | (g << 16) | (b << 8) | a`. */
	public function toRgbaInt():Int {
		var r = (red * 255.0 + 0.5).toInt();
		var g = (green * 255.0 + 0.5).toInt();
		var b = (blue * 255.0 + 0.5).toInt();
		var a = (alpha * 255.0 + 0.5).toInt();
		return ((r & 0xff) << 24) | ((g & 0xff) << 16) | ((b & 0xff) << 8) | (a & 0xff);
	}

	@:allow(haxeon.canvas.Paint)
	@:allow(haxeon.canvas.SolidPaint)
	@:allow(haxeon.canvas.GradientStop)
	@:allow(haxeon.canvas.TextColorRange)
	@:allow(haxeon.canvas.TextLayout)
	private function nativeValue():nkcanvas_color {
		var result = new nkcanvas_color();
		result.set_red(red);
		result.set_green(green);
		result.set_blue(blue);
		result.set_alpha(alpha);
		return result;
	}
}

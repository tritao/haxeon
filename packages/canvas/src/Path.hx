package haxeon.canvas;

import nativekit.ffi.NativeKitCanvas;
import nativekit.ffi.NativeKitCanvas.CanvasPathVerb;

/** Immutable reusable path geometry resource. */
class Path extends CanvasResource {
	@:allow(haxeon.canvas.PathBuilder)
	private function new(value:nkcanvas_resource)
		super(value);
}

/** Mutable encoder for immutable Path geometry. */
class PathBuilder {
	var elements:Array<nkcanvas_path_element>;
	final elementScratch:Array<nkcanvas_path_element> = [];

	/** An empty builder. */
	public function new() {
		elements = [];
	}

	/** Removes everything built, and returns the builder. */
	public function clear():PathBuilder {
		elements.truncate(0);
		return this;
	}

	/** Starts a subpath at (`x`, `y`). */
	public function moveTo(x:Float, y:Float):PathBuilder {
		append(CanvasPathVerb.MoveTo, 2, x, y);
		return this;
	}

	/** Adds a line to (`x`, `y`). */
	public function lineTo(x:Float, y:Float):PathBuilder {
		append(CanvasPathVerb.LineTo, 2, x, y);
		return this;
	}

	/** Adds a clockwise rounded rectangle with a radius clamped to its bounds. */
	public function roundRect(x:Float, y:Float, width:Float, height:Float,
			radius:Float):PathBuilder {
		if (width <= 0.0 || height <= 0.0)
			throw new Exception("Rounded rectangle requires positive bounds");
		var value = radius.min(width.min(height) * 0.5).max(0.0);
		if (value <= 0.0)
			return moveTo(x, y).lineTo(x + width, y).lineTo(x + width, y + height)
				.lineTo(x, y + height).close();
		var k = 0.5522848;
		var control = value * k;
		moveTo(x + value, y).lineTo(x + width - value, y)
			.cubicTo(x + width - value + control, y, x + width, y + value - control,
			x + width, y + value)
			.lineTo(x + width, y + height - value)
			.cubicTo(x + width, y + height - value + control, x + width - value + control,
			y + height, x + width - value, y + height)
			.lineTo(x + value, y + height)
			.cubicTo(x + value - control, y + height, x, y + height - value + control,
			x, y + height - value)
			.lineTo(x, y + value)
			.cubicTo(x, y + value - control, x + value - control, y, x + value, y)
			.close();
		return this;
	}

	/** Adds a quadratic curve to (`x`, `y`) through its control point. */
	public function quadraticTo(controlX:Float, controlY:Float, x:Float, y:Float):PathBuilder {
		append(CanvasPathVerb.QuadraticTo, 4, controlX, controlY, x, y);
		return this;
	}

	/** Adds a cubic curve to (`x`, `y`) through its two control points. */
	public function cubicTo(control1X:Float, control1Y:Float, control2X:Float, control2Y:Float, x:Float,
			y:Float):PathBuilder {
		append(CanvasPathVerb.BezierTo, 6, control1X, control1Y, control2X, control2Y, x, y);
		return this;
	}

	/** Adds an arc of `radius` tangent to the two lines through the tangent points. */
	public function arcTo(tangent1X:Float, tangent1Y:Float, tangent2X:Float, tangent2Y:Float,
			radius:Float):PathBuilder {
		append(CanvasPathVerb.ArcTo, 5, tangent1X, tangent1Y, tangent2X, tangent2Y, radius);
		return this;
	}

	/** Closes the subpath with a line to its start. */
	public function close():PathBuilder {
		append(CanvasPathVerb.Close);
		return this;
	}

	/** The path built so far, as a native resource. */
	public function build():Path {
		if (elements.length == 0)
			throw new Exception("Cannot build an empty path");
		var made = NativeKitCanvas.nkcanvas_path_create(elements);
		CanvasResult.check(made.status, "path.build");
		return new Path(made.out_path);
	}

	function append(verb:CanvasPathVerb, count:Int = 0, a:Float = 0.0, b:Float = 0.0, c:Float = 0.0,
			d:Float = 0.0, e:Float = 0.0, f:Float = 0.0):Void {
		var index = elements.length;
		if (index == elementScratch.length) elementScratch.push(new nkcanvas_path_element());
		var element = elementScratch[index];
		element.set_verb(verb);
		if (count > 0) element.set_values(0, a);
		if (count > 1) element.set_values(1, b);
		if (count > 2) element.set_values(2, c);
		if (count > 3) element.set_values(3, d);
		if (count > 4) element.set_values(4, e);
		if (count > 5) element.set_values(5, f);
		elements.push(element);
	}
}

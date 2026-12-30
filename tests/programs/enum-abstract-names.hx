// A raw-value enum or a Flags enum abstract prints its names wherever it becomes a String: concatenation, interpolation,
// and toString(). A code outside the cases, made by a cast, prints as Owner(raw).
import runtime.ValueText;

enum Shape:Int {
	Circle = 1;
	Square = 2;
}

enum Mime:String {
	Json = "application/json";
}

enum abstract Access(Int) implements Flags {
	var Read = 1;
	var Write = 2;
}

function main():Int {
	var shape = Shape.Square;
	if ("shape " + shape != "shape Square")
		return 1;
	if ('${shape}' != "Square" || '$shape' != "Square" || shape.toString() != "Square")
		return 2;
	if ('${Mime.Json}' != "Json")
		return 3;
	var unknown:Shape = cast 9;
	if ("" + unknown != "Shape(9)")
		return 4;
	var access = Access.Read | Access.Write;
	if ("" + access != "Access[Read | Write]" || '$access' != "Access[Read | Write]")
		return 5;
	if (ValueText.of(3) != "3" || ValueText.of(1.5) != "1.5")
		return 6;
	var maybe:Null<Shape> = null;
	if ("" + maybe != "null" || '${maybe}' != "null")
		return 7;
	maybe = Shape.Circle;
	if ("" + maybe != "Circle" || '$maybe' != "Circle")
		return 8;
	// Interpolation joins mixed branches as Dynamic.
	var width:Null<Float> = null;
	if ('${width == null ? "style" : width}' != "style")
		return 9;
	return 42;
}

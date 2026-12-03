// An enum that declares toString() is converted to text through it where its type is the static one: interpolation,
// concatenation and Std.string, and a nullable one holding null is "null". Through Dynamic it prints its case.
enum Shape {
	Circle(radius:Int);
	Square;

	public function toString():String
		return switch this {
			case Circle(radius): 'circle of $radius';
			case Square: "square";
		}
}

function main():Int {
	var circle = Shape.Circle(2), absent:Null<Shape> = null, present:Null<Shape> = Square;
	if ('$circle' != "circle of 2" || "a " + circle != "a circle of 2" || Std.string(Shape.Square) != "square")
		return 1;
	if ('$absent' != "null" || '$present' != "square")
		return 2;
	var erased:Dynamic = circle;
	if ('$erased' != "Circle(2)")
		return 3;
	return 42;
}

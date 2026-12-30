// Type.enumIndex is the position of an enum value's constructor in its declaration.
enum Shape {
	Circle(radius:Int);
	Square;
	Triangle(a:Int, b:Int);
}

function main():Int {
	var shapes = [Square, Circle(3), Triangle(1, 2)];
	var checks = [
		runtime.EnumOf.enumIndex(Circle(9)) == 0,
		runtime.EnumOf.enumIndex(Square) == 1,
		runtime.EnumOf.enumIndex(Triangle(1, 1)) == 2,
		runtime.EnumOf.enumIndex(shapes[0]) == 1,
		runtime.EnumOf.enumIndex(shapes[1]) == 0,
		runtime.EnumOf.enumIndex(shapes[2]) == 2
	];
	for (index in 0...checks.length)
		if (!checks[index])
			return index + 1;
	return 42;
}

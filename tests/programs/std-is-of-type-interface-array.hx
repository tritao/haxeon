interface Shape {
	function area():Float;
}

class Circle implements Shape {
	public function new() {}

	public function area():Float
		return 1.0;
}

function main():Int {
	var shape:Shape = new Circle();
	var shapes:Array<Shape> = [shape];
	if (!(shape is Circle))
		return 1;
	if (!(shapes[0] is Circle))
		return 2;
	if (!(shapes[0] is Shape))
		return 3;
	return 42;
}

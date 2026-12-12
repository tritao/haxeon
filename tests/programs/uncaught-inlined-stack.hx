// An exception nothing catches ends the program with its stack, every Haxe frame named with the line of its call, whichever
// calls a backend inlined: a release build compiled ahead of time restores the frames the C compiler inlined when the report
// names them, not when the exception is thrown.

class Shapes {
	public var total = 0;

	public function new() {}

	public function measure(depth:Int):Int {
		if (depth > 3)
			throw 'too deep: $depth';
		total += depth;
		return depth * 2;
	}

	public function walk(depth:Int):Int
		return measure(depth + 1) + 1;
}

function outer(shapes:Shapes, depth:Int):Int
	return shapes.walk(depth) + shapes.walk(depth + 1);

function main():Int {
	var shapes = new Shapes();
	var first = outer(shapes, 1);
	return first + outer(shapes, 5);
}

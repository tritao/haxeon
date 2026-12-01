// `value is Type`: a type test at run time, against classes and their subclasses, interfaces, enums, typedefs naming a
// class, and the basic types. `is` is a word only between a value and a type, so it stays usable as a name.

interface Shape {}

class Square implements Shape {
	public function new() {}
}

class Tile extends Square {
	public function new()
		super();
}

enum Mode {
	On;
	Off;
}

typedef Block = Square;

function main():Int {
	var tile:Dynamic = new Tile(), square:Dynamic = new Square(), mode:Dynamic = On;
	if (!(tile is Tile) || !(tile is Square) || !(tile is Shape) || square is Tile)
		return 1;
	if (!(mode is Mode) || mode is Square || !(square is Block))
		return 2;
	var number:Dynamic = 5, fraction:Dynamic = 2.5, text:Dynamic = "five", flag:Dynamic = true, list:Dynamic = [1, 2];
	if (!(number is Int) || !(fraction is Float) || fraction is Int || !(text is String) || text is Int)
		return 3;
	if (!(flag is Bool) || flag is String || !(list is Array) || list is String)
		return 4;
	var missing:Dynamic = null;
	if (missing is String || missing is Square)
		return 5;
	// `is` binds tighter than `&&` and `||`, and as tightly as `==`.
	var both = tile is Square && number is Int, either = text is Int || flag is Bool;
	if (!both || !either)
		return 6;
	var is = 40;
	return is + 2;
}

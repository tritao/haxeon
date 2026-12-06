// `value is Type`: a type test at run time, against classes and their subclasses, interfaces, enums, typedefs naming a
// class, the basic types, `haxe.Int64` and `std.bytes.Bytes`. `is` is a word only between a value and a type, so it stays usable as a name.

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
	// `haxe.Int64` is the 64-bit value here as in any type, so a test against it narrows to that value. An Int is an Int64
	// too, as it widens to one without loss; an Int64 is no Int.
	var wide:Dynamic = haxe.Int64.make(1, 2);
	if (!(wide is haxe.Int64) || !(number is haxe.Int64) || wide is Int)
		return 7;
	if (wide is haxe.Int64 && haxe.Int64.compare(cast wide, haxe.Int64.make(1, 2)) != 0)
		return 8;
	var data:Dynamic = std.bytes.Bytes.alloc(2);
	if (!(data is std.bytes.Bytes) || text is std.bytes.Bytes || wide is std.bytes.Bytes)
		return 9;
	var is = 40;
	return is + 2;
}

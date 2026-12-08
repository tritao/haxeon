// A failed runtime check throws the same message on every target: HashLink's runtime names the failure, and both Wasm backends
// throw that text. Never null, which code that keeps a failure to rethrow later reads as none. HashLink throws the text as raw
// bytes, not a String, so the test reads the caught value's text.
struct Point {
	public final x:Int;

	public function new(x:Int)
		this.x = x;
}

class Box {
	public var value:Int;

	public function new(value:Int)
		this.value = value;
}

function failure(run:() -> Void):String {
	try {
		run();
	} catch (error:Dynamic) {
		return '$error';
	}
	return "nothing thrown";
}

function main():Int {
	var ints = [1, 2], points = [new Point(1)];
	if (failure(() -> ints[2] = 3) != "Array index out of bounds"
		|| failure(() -> ints[-1]) != "Array index out of bounds")
		return 1;
	if (failure(() -> points[1] = new Point(2)) != "Array index out of bounds"
		|| failure(() -> points[3].x) != "Array index out of bounds")
		return 2;
	var box:Null<Box> = ints.length > 5 ? new Box(1) : null;
	// HashLink's JIT also names the field (`Null access .value`); Wasm keeps one message for every null check.
	if (!StringTools.startsWith(failure(() -> box.value = 2), "Null access"))
		return 3;
	if (failure(() -> haxe.Int64.parseString("4x")) != "Invalid Int64 string")
		return 4;
	var empty:Array<Int> = [];
	if (failure(() -> empty.resize(-1)) != "Array.resize length must be non-negative")
		return 5;
	return 42;
}

// A Dynamic cast to an interface: a struct is boxed, a box and a class instance pass as they are, anything else throws.
interface Shape {
	function area():Int;
}

interface Named {
	function name():String;
}

struct Square implements Shape implements Named {
	public final side:Int;

	public function new(side:Int)
		this.side = side;

	public function area():Int
		return side * side;

	public function name():String
		return "square";
}

struct Strip implements Shape {
	public final width:Int;
	public final label:String;

	public function new(width:Int, label:String) {
		this.width = width;
		this.label = label;
	}

	public function area():Int
		return width + label.byteLength();
}

struct Plain {
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

class Disc implements Shape {
	public function new() {}

	public function area():Int
		return 3;
}

class Ring extends Disc {
	override public function area():Int
		return 5;
}

function shape(value:Dynamic):Shape
	return cast(value, Shape);

function rejects(value:Dynamic):Bool {
	try {
		shape(value).area();
	} catch (_:Dynamic) {
		return true;
	}
	return false;
}

function main():Int {
	if (shape(new Square(4)).area() != 16)
		return 1;
	if (shape(new Strip(2, "abc")).area() != 5)
		return 2;
	var boxed:Shape = new Square(3), erased:Dynamic = boxed;
	if (shape(erased).area() != 9)
		return 3;
	// One interface's box is cast to another its value implements.
	if (cast(erased, Named).name() != "square")
		return 4;
	if (shape(new Disc()).area() != 3 || shape(new Ring()).area() != 5)
		return 5;
	if (!rejects(new Plain(1)) || !rejects(7) || !rejects("text"))
		return 6;
	return 42;
}

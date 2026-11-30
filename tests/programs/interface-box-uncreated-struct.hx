// A struct that implements an interface but that the program never creates has its methods pruned; the interface's
// casts and box type identities must leave it out rather than ask for its methods (IrValueInterfaceBoxes, created).
interface Shape {
	function area():Int;
}

struct Unused implements Shape {
	final side:Int;

	public function new(side:Int)
		this.side = side;

	public function area():Int
		return side * side;
}

struct Used implements Shape {
	final width:Int;

	public function new(width:Int)
		this.width = width;

	public function area():Int
		return width * 6;
}

function main():Int {
	var dynamic:Dynamic = new Used(7);
	var shape:Shape = cast dynamic;
	return shape.area();
}

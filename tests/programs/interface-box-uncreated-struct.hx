// A struct that implements an interface but that the program never creates has its methods pruned (or, on Wasm, which walks
// without pruning, never typed); the interface's casts and box type identities must leave it out, and a type test of it or
// a cast to it must not ask for its box (IrValueInterfaceBoxes, created; IrProgram.createdClasses). Wasm's case, a library
// struct demand typing never typed, needs a package build: the site's circuit-run build over haxeon-ui covers it.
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
	if (Std.isOfType(dynamic, Unused))
		return 1;
	if (shape.area() == 0) {
		var unused:Unused = cast dynamic;
		return unused.area();
	}
	return shape.area();
}

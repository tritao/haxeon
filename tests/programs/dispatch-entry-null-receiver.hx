// A call through a dispatch entry on a null receiver throws a catchable null access, for an interface and for a class whose
// subclasses differ: the entry checks its receiver before it reads the class id.
interface Shape {
	function area():Int;
}

class Square implements Shape {
	public function new() {}

	public function area():Int
		return 4;
}

class Circle implements Shape {
	public function new() {}

	public function area():Int
		return 3;
}

enum Size {
	Small;
	Large(by:Int);
}

class Sizer {
	public function new() {}

	public function size(value:Int):Size
		return Small;
}

class LargeSizer extends Sizer {
	override public function size(value:Int):Size
		return Large(value);
}

/** 1 when `use` throws a null access that `catch (e:haxe.Exception)` catches. */
function throws(use:() -> Void):Int {
	try {
		use();
	} catch (e:haxe.Exception) {
		return 1;
	}
	return 0;
}

@:nullSafety(Off)
function main():Int {
	var shapes:Array<Null<Shape>> = [new Square(), new Circle(), null];
	var sizers:Array<Null<Sizer>> = [new Sizer(), new LargeSizer(), null];
	var sum = shapes[0].area() + shapes[1].area();
	var large = switch sizers[1].size(5) {
		case Large(by): by;
		case Small: 0;
	};
	if (sum != 7 || large != 5)
		return 1;
	return throws(() -> shapes[2].area()) + throws(() -> sizers[2].size(1)) == 2 ? 42 : 2;
}

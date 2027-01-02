// Valid final methods, override final methods, static methods sharing a name across subclasses, and abstract method implementations.
class Base {
	public function new() {}

	public final function id():Int return 7;

	public function label():String
		return "base";

	public static function tag():String
		return "Base";
}

class Mid extends Base {
	public function new()
		super();

	override public final function label():String return "mid";

	public static function tag():String
		return "Mid";
}

class Leaf extends Mid {
	public function new()
		super();
}

abstract class Shape {
	public function new() {}

	abstract public function area():Int;
}

class Square extends Shape {
	final side:Int;

	public function new(side:Int) {
		super();
		this.side = side;
	}

	public function area():Int
		return side * side;
}

class ScaledSquare extends Square {
	final factor:Int;

	public function new(side:Int, factor:Int) {
		super(side);
		this.factor = factor;
	}

	override public function area():Int
		return super.area() * factor;
}

class Main {
	static function main():Void {
		var leaf:Base = new Leaf();
		var sq:Shape = new Square(3);
		var scaled:Shape = new ScaledSquare(3, 2);
		Sys.println(leaf.id() + ":" + leaf.label() + ":" + Base.tag() + ":" + Mid.tag() + ":" + sq.area() + ":"
			+ scaled.area());
	}
}

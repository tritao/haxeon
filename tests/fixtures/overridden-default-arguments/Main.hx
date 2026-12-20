class Base {
	public function new() {}

	public function step(by:Int = 1, double:Bool = false, scale:Float = 1.0):Int
		return Math.trunc((double ? by * 2 : by) * scale);

	public function maybe(value:Null<Int>):Int
		return value == null ? -1 : value;

	public function lookup(key:Int):Null<Int>
		return key > 0 ? key : null;
}

class Derived extends Base {
	override public function step(by:Int = 10, double:Bool = true, scale:Float = 1.0):Int
		return double ? by * 3 : by + 100;

	override public function maybe(value:Null<Int>):Int
		return value == null ? -2 : value * 2;

	override public function lookup(key:Int):Null<Int>
		return key > 1 ? key * 10 : null;
}

class Deeper extends Derived {
	override public function step(by:Int = 5, double:Bool = false, scale:Float = 2.0):Int
		return super.step(by, double, scale) + 1000;
}

abstract class Shape {
	public function new() {}

	public abstract function grow(by:Int = 3):Int;
}

class Square extends Shape {
	public function grow(by:Int = 4):Int
		return by * by;
}

class Circle extends Shape {
	public function grow(by:Int = 5):Int
		return by + 1;
}

interface Scaler {
	function scaleBy(factor:Int = 2):Int;
}

class Twice implements Scaler {
	public function new() {}

	public function scaleBy(factor:Int = 2):Int
		return factor * 2;
}

class Thrice implements Scaler {
	public function new() {}

	public function scaleBy(factor:Int = 7):Int
		return factor * 3;
}

/*OVERRIDE*/

class Census {
	public static var base:Base = new Derived();
	public static var shape:Shape = new Circle();
	public static var scaler:Scaler = new Thrice();

	public static function prepare():Void {
		base = new Derived();
		shape = new Circle();
		scaler = new Thrice();
	}

	/** Explicit arguments and omitted defaults through overridden, abstract and interface methods: no box. */
	public static function perform(n:Int):Int {
		var total = 0;
		for (_ in 0...n) {
			total += base.step(1, false, 1.0);
			total += base.step();
			total += base.maybe(3);
			total += shape.grow(2);
			total += scaler.scaleBy(4);
			var found = base.lookup(2);
			if (found != null)
				total += found;
		}
		return total;
	}
}

class Main {
	static function steps(base:Base):Int
		return base.step(2, true, 1.0) + base.step() + base.step(null, false) + base.step(3, null, 2.0);

	static function maybes(base:Base, boxed:Array<Null<Int>>):Int
		return base.maybe(4) + base.maybe(null) + base.maybe(boxed[0]) + base.maybe(boxed[1]);

	static function lookups(base:Base):Int {
		var hit = base.lookup(2), miss = base.lookup(0);
		return (hit == null ? -100 : hit) + (miss == null ? 7 : miss);
	}

	static function main():Int {
		// Each call runs the receiver's method with that method's own defaults, an explicit null taking the default too.
		// Base: step(2, true) = 4, step() = 1, step(null, false) = 1, step(3, null, 2.0) = 6.
		if (steps(new Base()) != 12)
			return 1;
		// Derived: step(2, true) = 6, step() = 30, step(null, false) = 110, step(3, null, 2.0) = 9.
		if (steps(new Derived()) != 155)
			return 2;
		// Deeper runs Derived's body with its own defaults: step(2, true) = 1006, step() = 1105, step(null, false) = 1105,
		// step(3, null, 2.0) = 1103.
		if (steps(new Deeper()) != 4319)
			return 3;
		var boxed:Array<Null<Int>> = [5, null];
		if (maybes(new Base(), boxed) != 4 - 1 + 5 - 1)
			return 4;
		if (maybes(new Derived(), boxed) != 8 - 2 + 10 - 2)
			return 5;
		if (lookups(new Base()) != 2 + 7 || lookups(new Derived()) != 20 + 7)
			return 6;
		var shapes:Array<Shape> = [new Square(), new Circle()];
		if (shapes[0].grow() + shapes[0].grow(2) + shapes[1].grow() + shapes[1].grow(2) != 16 + 4 + 6 + 3)
			return 7;
		var scalers:Array<Scaler> = [new Twice(), new Thrice()];
		if (scalers[0].scaleBy() + scalers[0].scaleBy(5) + scalers[1].scaleBy() + scalers[1].scaleBy(5)
			!= 4 + 10 + 21 + 15)
			return 8;
		// A method value takes the dispatch entry, its arguments boxed.
		var step = new Derived().step;
		if (step(1, false) != 101 || step() != 30)
			return 9;
		var missing:Null<Base> = null, threw = false;
		try (cast missing:Base).step(1, true, 1.0) catch (error:Dynamic) threw = true;
		if (!threw)
			return 10;
		Census.prepare();
		// step(1, false, 1.0) = 101, step() = 30, maybe(3) = 6, Circle.grow(2) = 3, Thrice.scaleBy(4) = 12, lookup(2) = 20.
		if (Census.perform(1) != 172)
			return 11;
		/*OVERRIDE-USE*/
		return 42;
	}
}

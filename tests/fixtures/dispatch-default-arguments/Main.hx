class Counter {
	public var total:Int = 0;

	public function new() {}

	public function add(amount:Int, twice:Bool = false, scale:Float = 1.0):Int {
		total += Math.trunc(amount * scale) * (twice ? 2 : 1);
		return total;
	}
}

class Base {
	public function new() {}

	public function step(by:Int = 1, double:Bool = false):Int
		return double ? by * 2 : by;
}

class Derived extends Base {
	override public function step(by:Int = 10, double:Bool = true):Int
		return double ? by * 3 : by + 100;
}

/*OVERRIDE*/

class Census {
	public static var counter:Counter = new Counter();

	public static function prepare():Void
		counter = new Counter();

	public static function perform(n:Int):Int {
		for (_ in 0...n) counter.add(1, true, 2.0);
		return counter.total;
	}
}

class Main {
	static function run(base:Base):Int
		return base.step(2, false) + base.step();

	static function main():Int {
		var counter = new Counter();
		if (counter.add(1, true, 2.0) != 4 || counter.add(2) != 6 || counter.add(3, false) != 9) return 1;
		// A method with an override runs the receiver's, with that method's own defaults.
		if (run(new Base()) != 3 || run(new Derived()) != 132) return 2;
		var missing:Null<Counter> = null, threw = false;
		try (cast missing:Counter).add(1, true, 1.0) catch (error:Dynamic) threw = true;
		if (!threw) return 3;
		Census.prepare();
		if (Census.perform(1) != 4) return 4;
		/*OVERRIDE-USE*/
		return 42;
	}
}

struct Vec {
	public var x:Float;
	public var y:Float;

	public function plus(?other:Vec, scale:Float = 1.0):Vec {
		if (other == null) return Vec(x * scale, y * scale);
		return Vec(x + other.x * scale, y + other.y * scale);
	}

	public function positive():Null<Vec>
		return size() > 0 ? Vec(x, y) : null;

	public function size():Float {
		var sum = 0.0;
		for (part in 0...2) sum += part == 0 ? x : y;
		return sum;
	}
}

interface Source {
	function next(at:Int, ?last:Int, step:Int = 100000):Null<Int>;
}

class Even implements Source {
	public function new() {}

	public function next(at:Int, ?last:Int, step:Int = 200000):Null<Int>
		return at % 2 == 0 ? (last ?? at) + step : null;
}

class Every implements Source {
	public function new() {}

	public function next(at:Int, ?last:Int, step:Int = 300000):Null<Int>
		return last == null ? step : last + at;
}

class Census {
	static final SOURCES:Array<Source> = [new Even(), new Every()];

	public static function prepare():Void
		SOURCES[0].next(0);

	static function half(value:Int):Null<Int>
		return value % 2 == 0 ? value >> 1 : null;

	static function root(value:Null<Float>):Null<Float>
		return value == null ? null : value * 0.5;

	/** 4 for each round: nullable scalars and structs through loops, calls, defaults, struct methods and an interface. */
	public static function perform(n:Int):Int {
		var total = 0;
		for (round in 0...n) {
			var at:Null<Vec> = null, count:Null<Int> = null, ratio:Null<Float> = null;
			for (step in 0...3) {
				at = step == 1 ? null : Vec(round + 1, step).plus(at).positive();
				count = step == 0 ? half(round) : count;
				ratio = root(step == 0 ? 8.0 : ratio);
			}
			if (at != null && at.plus(at, 2.0).size() == 3 * at.size()) total += 1;
			if ((count == null) == (round % 2 == 1)) total += 1;
			var source = SOURCES[round & 1], last = source.next(round);
			if (ratio == 1.0 && source.next(round, last, 2) == (round % 2 == 0 ? round + 200002 : 300000 + round))
				total += 1;
			if (at?.positive() != null) total += 1;
		}
		return total;
	}
}

class Main {
	static function main():Int {
		Census.prepare();
		if (Census.perform(5) != 20) return 1;
		#if !wasm
		var before = std.memory.Collector.allocations();
		if (Census.perform(2000) != 8000) return 2;
		if (std.memory.Collector.allocations() != before) return 3;
		#end
		return 42;
	}
}

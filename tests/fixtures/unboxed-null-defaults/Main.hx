struct Vec {
	public var x:Float;
	public var y:Float;

	public function plus(?other:Vec, scale:Float = 1.0):Vec {
		if (other == null) return Vec(x * scale, y * scale);
		return Vec(x + other.x * scale, y + other.y * scale);
	}

	public function positive():Null<Vec>
		return size() > 0 ? Vec(x, y) : null;

	/** With defaults and a nullable result, and it writes to the struct it is called on. */
	public function shifted(?other:Vec, by:Float = 0.5):Null<Vec> {
		for (_ in 0...2) x += by;
		if (other != null) y += other.x;
		return x > 9.0 ? Vec(y, x) : null;
	}

	@:noInline public function above(least:Float = 0.5):Null<Vec>
		return x > least ? Vec(y, x) : null;

	public function size():Float {
		var sum = 0.0;
		for (part in 0...2) sum += part == 0 ? x : y;
		return sum;
	}
}

struct Segment {
	public var from:Vec;
	public var width:Int;
}

/** Structs in a class's fields, one of them inside another. */
class Kept {
	public var at:Vec = Vec(0.0, 0.0);
	public var segment:Segment = Segment(Vec(0.0, 0.0), 1);

	public function new() {}

	/** Whether each call writes to its field, and gives the value the field then has. */
	public function step():Bool {
		at.x = 0.0;
		segment.from.x = 8.5;
		segment.from.y = 1.0;
		var none = at.shifted(),
			low = at.above(),
			high = at.above(2.0),
			some = segment.from.shifted(Vec(2.0, 0.0));
		return none == null && at.x == 1.0 && low != null && low.y == 1.0 && high == null && some != null
			&& some.x == 3.0 && some.y == 9.5 && segment.from.y == 3.0;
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
	static final KEPT = new Kept();

	public static function prepare():Void {
		SOURCES[0].next(0);
		KEPT.step();
	}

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
			if (at?.positive() != null && KEPT.step()) total += 1;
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

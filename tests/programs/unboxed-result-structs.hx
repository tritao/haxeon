#if !wasm
import std.memory.Collector;
#end

/**
 * Enum values and structs that `@:noGc` functions make, pass, return, join and change without the collector's heap
 * (docs/design/NO_GC_ISLANDS.md): each function below runs many times, and what the collector was asked for is counted around it.
 * The methods have loops, so that calls of them stay calls. Wasm has no such count: it runs the program for its results.
 */
enum Mode {
	Fast;
	Slow;
	Off;
}

enum Fault {
	Empty;
	Above(limit:Int);
}

enum Shape {
	Dot;
	Circle(radius:Float);
	At(place:Vec);
	Named(name:String);
}

@:noGc struct Vec {
	public var x:Float;
	public var y:Float;

	public function add(other:Vec):Vec {
		var sum = x;
		for (round in 0...2)
			sum += round == 0 ? other.x : 0.0;
		return Vec(sum, y + other.y);
	}

	public function negated():Vec {
		var sum = 0.0;
		for (round in 0...2)
			sum -= round == 0 ? x : 0.0;
		return Vec(sum, -y);
	}

	/** Changes its receiver; a call that leaves the default out goes through an entry that only hands the receiver on. */
	public function shift(by:Float = 1.0):Void
		for (round in 0...2)
			x += round == 0 ? by : 0.0;

	/** Changes its receiver and returns a struct. */
	public function turn(by:Vec):Vec {
		for (_ in 0...2)
			x += by.x;
		y = by.y;
		return Vec(y, x);
	}
}

@:noGc struct Segment {
	public var from:Vec;
	public var to:Vec;
	public var length:Float;

	/** Changes its receiver's structs by their own methods, and copies one onto the other. */
	public function slide(by:Vec):Void {
		_ = from.turn(by);
		to.shift();
		for (_ in 0...2)
			length += 0.5;
		to = from;
		from.x = by.y;
	}
}

/** A struct that holds a nullable one. */
@:noGc struct Place {
	public var at:Null<Vec>;
	public var steps:Int;

	public function next():Place {
		var count = steps;
		for (round in 0...2)
			count += round;
		return Place(count % 2 == 0 ? null : Vec(count, 1.0), count);
	}
}

@:noGc interface Source {
	function shape(at:Int):Shape;
	function checked(at:Int):Result<Int, Fault>;
}

@:noGc final class Even implements Source {
	public function new() {}

	public function shape(at:Int):Shape
		return at % 2 == 0 ? Dot : Circle(at);

	public function checked(at:Int):Result<Int, Fault>
		return at % 2 == 0 ? Ok(at) : Err(Empty);
}

@:noGc class Every implements Source {
	public function new() {}

	public function shape(at:Int):Shape
		return At(Vec(at, 2.0));

	public function checked(at:Int):Result<Int, Fault>
		return at > 6 ? Err(Above(at)) : Ok(at);
}

/** An interface with a method that returns a struct: its classes still keep their own enum values and results unboxed. */
@:noGc interface Placer {
	function place(at:Int):Vec;
	function total(at:Int):Float;
}

/** An enum that only one of those classes uses, in its methods and in a field. */
enum Gait {
	Still;
	Pace(speed:Float);
}

@:noGc final class Walker implements Placer {
	var last:Gait = Still;

	public function new() {}

	public function place(at:Int):Vec
		return Vec(at, 1.0);

	function measured(at:Int):Result<Vec, Int> {
		var sum = at;
		for (round in 0...2)
			sum += round;
		return sum < 3 ? Err(sum) : Ok(Vec(sum, 1.0));
	}

	function gait(at:Int):Gait {
		var speed:Float = at;
		for (round in 0...2)
			speed += round;
		last = at % 2 == 0 ? Still : Pace(speed);
		return last;
	}

	public function total(at:Int):Float {
		var measure = switch measured(at) {
			case Ok(place): place.x + place.y;
			case Err(sum): -sum;
		};
		return measure + switch gait(at) {
			case Still: 0.5;
			case Pace(speed): speed;
		};
	}
}

@:noGc class Stander implements Placer {
	public function new() {}

	public function place(at:Int):Vec
		return Vec(1.0, at);

	public function total(at:Int):Float
		return at;
}

/** Where enum values and structs are kept. */
class Kept {
	public static var mode:Mode = Off;

	public var shape:Shape = Dot;
	public var place:Vec = Vec(0.0, 0.0);

	public function new() {}
}

@:noGc function checked(value:Int):Result<Int, Int> {
	var sum = value;
	for (round in 0...2)
		sum += round;
	return sum < 0 ? Err(sum) : Ok(sum + 1);
}

/** Two results taken apart by `try`: the first failure is this function's. */
@:noGc function chained(value:Int):Result<Int, Int> {
	var first = try checked(value), second = try checked(first - 5);
	return Ok(first + second);
}

/** A sum of 100 results, 5 of them failures. */
@:noGc function results():Int {
	var total = 0;
	for (value in 0...100)
		total += switch chained(value - 2) {
			case Ok(sum): sum;
			case Err(fault): -fault;
		};
	return total;
}

@:noGc function measured(value:Int, by:Vec):Result<Vec, Fault> {
	var sum = value;
	for (round in 0...2)
		sum += round;
	return sum < 3 ? Err(Empty) : sum > 90 ? Err(Above(sum)) : Ok(by.add(Vec(sum, 1.0)));
}

/** A result whose value is a struct and whose fault is an enum with and without a payload. */
@:noGc function structResults():Float {
	var total = 0.0;
	for (value in 0...100)
		total += switch measured(value, Vec(1.0, 2.0)) {
			case Ok(place): place.x + place.y;
			case Err(Empty): 1000.0;
			case Err(Above(limit)): limit * 0.5;
		};
	return total;
}

@:noGc function flipped(mode:Mode):Mode {
	var now = mode;
	for (_ in 0...2)
		now = switch now {
			case Fast: Slow;
			case Slow: Off;
			case Off: Fast;
		};
	return now;
}

@:noGc function modes():Int {
	var mode = Mode.Fast, total = 0;
	for (_ in 0...100) {
		mode = flipped(mode);
		Kept.mode = mode;
		total += switch Kept.mode {
			case Fast: 1;
			case Slow: 10;
			case Off: 100;
		};
	}
	return total;
}

@:noGc function area(shape:Shape):Float {
	var total = 0.0;
	for (round in 0...2)
		total += round == 0 ? 0.0 : switch shape {
			case Dot: 0.5;
			case Circle(radius): radius;
			case At(place): place.x - place.y;
			case Named(name): name.byteLength();
		};
	return total;
}

/** An enum value replaced in a loop, and kept in an object's field and an array's element. */
@:noGc function shapes(kept:Kept, all:Array<Shape>):Float {
	var shape = Shape.Dot, total = 0.0;
	for (at in 0...100) {
		shape = switch shape {
			case Dot: Circle(at);
			case Circle(radius): At(Vec(radius, 1.0));
			case At(_): Named("four");
			case Named(_): Dot;
		};
		kept.shape = shape;
		all[at & 3] = shape;
		total += area(kept.shape) + area(all[(at + 1) & 3]);
	}
	return total;
}

@:noGc function sums(by:Vec):Float {
	var sum = Vec(0.0, 0.0);
	for (at in 0...100)
		if (at % 3 == 2)
			sum.shift();
		else
			sum = sum.add(by);
	return sum.x + sum.y;
}

@:noGc function elements(items:Array<Vec>, by:Vec):Float {
	var total = 0.0;
	for (at in 0...items.length) {
		total += items[at].add(by).x + items[at].negated().y;
		items[at] = items[at].add(by);
	}
	return total;
}

/** Several returns, one of a local copied and changed. */
@:noGc function next(from:Vec, stop:Bool):Vec {
	if (stop)
		return from.add(from);
	var moved = from;
	moved.shift();
	return moved;
}

@:noGc function nexts():Float {
	var at = Vec(1.0, 1.0), total = 0.0;
	for (round in 0...100) {
		at = next(at, round % 25 == 0);
		total += at.x;
	}
	return total;
}

/** Structs changed by methods that change them only through another, in a local, in a struct's field and in an object's. */
@:noGc function changes(kept:Kept):Float {
	var local = Vec(1.0, 2.0), segment = Segment(Vec(1.0, 2.0), Vec(3.0, 4.0), 0.0);
	kept.place = Vec(1.0, 2.0);
	for (round in 0...100) {
		local.shift();
		_ = local.turn(Vec(0.25, round));
		segment.slide(local.negated());
		kept.place.shift();
	}
	return local.x + local.y * 1000.0 + segment.to.y + segment.length + kept.place.x;
}

@:noGc function places():Float {
	var place = Place(null, 1), total = 0.0;
	for (_ in 0...100) {
		place = place.next();
		total += place.at?.x ?? 0.25;
	}
	return total;
}

@:noGc function sourced(sources:Array<Source>):Float {
	var total = 0.0;
	for (at in 0...10) {
		var source = sources[at & 1];
		total += area(source.shape(at >> 1)) + switch source.checked(at) {
			case Ok(value): value;
			case Err(Empty): -1.0;
			case Err(Above(limit)): -limit;
		};
	}
	return total;
}

@:noGc function placed(placers:Array<Placer>):Float {
	var total = 0.0;
	for (at in 0...100) {
		var placer = placers[at & 1];
		total += placer.place(at >> 1).x + placer.total(at >> 1);
	}
	return total;
}

/** What the functions return, worked out by the compiler from before enum values and structs stayed unboxed in them. */
final EXPECTED = [9607.0, 6921.5, 3763.0, 4877.0, 234.0, 45.0, 15150.0, 99253.0, 2612.5, 18.5, 4479.5];

function objects():Int64
	return #if wasm 0 #else Collector.allocations() #end;

function allocated():Int64
	return #if wasm 0 #else Collector.allocatedBytes() #end;

function main():Int {
	var kept = Kept(),
		all:Array<Shape> = [Dot, Dot, Dot, Dot],
		items = [for (at in 0...10) Vec(at, 1.0)],
		sources:Array<Source> = [Even(), Every()],
		placers:Array<Placer> = [Walker(), Stander()],
		values = [for (_ in 0...11) 0.0],
		counts = [for (_ in 0...11)(0:Int64)],
		bytes = [for (_ in 0...11)(0:Int64)];
	for (at in 0...values.length) {
		var before = objects(),
			beforeBytes = allocated(),
			value = switch at {
				case 0: results();
				case 1: structResults();
				case 2: modes();
				case 3: shapes(kept, all);
				case 4: sums(Vec(1.0, 2.0));
				case 5: elements(items, Vec(1.0, 2.0));
				case 6: nexts();
				case 7: changes(kept);
				case 8: places();
				case 9: sourced(sources);
				default: placed(placers);
			};
		bytes[at] = allocated() - beforeBytes;
		counts[at] = objects() - before;
		values[at] = value;
	}
	var wrong = 0;
	for (at in 0...values.length) {
		println('$at: ${values[at]}, ${counts[at]} objects, ${bytes[at]} bytes');
		if (counts[at] != 0 || bytes[at] != 0 || values[at] != EXPECTED[at])
			wrong++;
	}
	return wrong == 0 ? 42 : 1;
}

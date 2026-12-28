import std.bytes.Bytes;
import std.memory.Arena;
#if !wasm
import std.memory.Collector;
#end

/**
 * `Null<T>` of a number, a Bool or a struct is a flag and a value in locals, arguments, results and fields, and an argument with a
 * default reaches its function unboxed (docs/adr/0023-nullable-scalars-unboxed.md): each `@:noGc` function below runs many times and
 * asks the collector for nothing. The numbers are past the small integers HashLink keeps boxes of, which would hide a box. Wasm runs
 * the same program for its results, and `DispatchDefaultArgumentsMain` counts there.
 */
struct Vec {
	public var x:Float;
	public var y:Float;

	/** Takes a nullable struct and a default, and returns from two places. */
	@:noGc public function plus(?other:Vec, scale:Float = 1.0):Vec {
		if (other == null)
			return Vec(x * scale, y * scale);
		return Vec(x + other.x * scale, y + other.y * scale);
	}

	/** Returns a nullable struct, and calls a method on its receiver. */
	@:noGc public function unit():Null<Vec> {
		var size = length();
		return size == 0 ? null : Vec(x / size, y / size);
	}

	@:noGc public function length():Float {
		var sum = 0.0;
		for (value in 0...2)
			sum += value == 0 ? x * x : y * y;
		return Math.sqrt(sum);
	}

	/** Changes its receiver, by a default. */
	@:noGc public function shift(by:Float = 1.0):Void
		x += by;

	/** Changes its receiver in a loop, takes a nullable struct and a default, and returns a nullable struct. */
	@:noGc public function push(?other:Vec, by:Float = 0.5):Null<Vec> {
		for (_ in 0...2)
			x += by;
		if (other != null)
			y += other.x;
		return x > 9.0 ? Vec(y, x) : null;
	}
}

@:noGc interface Source {
	function next(at:Int, ?last:Int, step:Int = 100000):Null<Int>;
}

@:noGc final class Even implements Source {
	public function new() {}

	public function next(at:Int, ?last:Int, step:Int = 200000):Null<Int>
		return at % 2 == 0 ? (last ?? at) + step : null;
}

@:noGc class Every implements Source {
	public function new() {}

	public function next(at:Int, ?last:Int, step:Int = 300000):Null<Int>
		return last == null ? step : last + at;
}

struct Pair {
	public var first:Vec;
	public var second:Int;
}

/** Fields that hold a nullable value. */
class Kept {
	public var count:Null<Int> = null;
	public var ratio:Null<Float> = null;
	public var place:Null<Vec> = null;
	public var at:Vec = Vec(0.0, 0.0);
	public var pair:Pair = Pair(Vec(0.0, 0.0), 0);

	public function new() {}
}

@:noGc function half(value:Int):Null<Int>
	return value % 2 == 0 ? value >> 1 : null;

@:noGc function root(value:Null<Float>):Null<Float>
	return value == null || value < 0.0 ? null : Math.sqrt(value);

@:noGc function wide(value:Null<Int64>, flag:Null<Bool>):Null<Int64>
	return flag == null ? value : flag ? 5000000000 : null;

@:noGc function keep<T>(value:Null<T>, other:T):T
	return value ?? other;

/** Nullable scalars from a loop, a switch and a branch. */
@:noGc function scalars(from:Int):Float {
	var found:Null<Int> = null, best:Null<Float> = from % 3 == 0 ? null : from + 0.5;
	for (at in from...from + 5)
		if (found == null)
			found = half(at);
		else if (at % 4 == 0)
			found = null;
	switch from & 3 {
		case 0:
			best = null;
		case 1:
			best = root(best);
		default:
	}
	var far = wide(from % 2 == 0 ? null : 7000000000, from % 3 == 0 ? null : from % 5 == 0);
	return (found ?? 1) + (best ?? 2.0) + (far == null ? 3 : 4) + keep(half(from), 5) + keep(root(best), 0.25);
}

/** Nullable structs, assigned in a loop, passed, returned and tested. */
@:noGc function structs(from:Int):Float {
	var at:Null<Vec> = null;
	for (round in 0...4)
		at = round == 2 ? null : Vec(from, round).plus(at, 0.5).unit();
	var moved = at == null ? Vec(1.0, 1.0) : at.plus(at);
	return moved.x + moved.plus().y + (at?.length() ?? 0.0) + keep(at, moved).x;
}

/** Defaults left out, given and taken from a nullable value, on a class and an array's element. */
@:noGc function defaults(even:Even, items:Array<Vec>, from:Int):Float {
	var last = even.next(from);
	items[from & 1].shift();
	items[from & 1].shift(0.5);
	return (last ?? 4) + (even.next(from, last) ?? 5) + (even.next(from, 100000, 200000) ?? 6);
}

/** The same through an interface. */
@:noGc function dispatched(source:Source, from:Int):Float {
	var last = source.next(from);
	return (last ?? 1) + (source.next(from, last) ?? 2) + (source.next(from, last, from) ?? 3);
}

@:noGc function fields(kept:Kept, from:Int):Float {
	kept.count = half(from);
	kept.ratio = root(from);
	kept.place = Vec(from, 1.0).unit();
	kept.at.shift();
	var place = kept.place;
	return (kept.count ?? 1) + (kept.ratio ?? 2.0) + (place == null ? 3.0 : place.x);
}

/** A method with defaults changes the struct it is called on: a local, a field, a field's field and an array's element. */
function changes(kept:Kept, items:Array<Vec>):Bool {
	var local = Vec(1.0, 2.0), pair = Pair(Vec(1.0, 2.0), 3);
	kept.at = Vec(1.0, 2.0);
	kept.pair = Pair(Vec(1.0, 2.0), 3);
	items[0] = Vec(1.0, 2.0);
	for (round in 0...10) {
		var other = round % 2 == 0 ? null : Vec(round, 1.0);
		local.shift();
		_ = local.push(other);
		pair.first.shift();
		_ = pair.first.push(other);
		kept.at.shift();
		_ = kept.at.push(other);
		kept.pair.first.shift();
		_ = kept.pair.first.push(other);
		items[0].shift();
		_ = items[0].push(other);
	}
	for (value in [local, pair.first, kept.at, kept.pair.first, items[0]])
		if (value.x != 21.0 || value.y != 27.0)
			return false;
	return local.push(by: 1.0)?.y == 23.0;
}

/** The library's methods with defaults. */
@:noGc function views(bytes:Bytes, arena:Arena):Int {
	var mark = arena.save();
	defer arena.restore(mark);
	var odd = arena.allocBytes(3, 1), aligned = arena.allocBytes(64, 64), plain = arena.allocBytes(8);
	odd.set(2, 1);
	aligned.set(63, 2);
	plain.set(7, 3);
	return bytes.view().length + bytes.view(8).get(0) + bytes.view(8, 4).length + odd.get(2) + aligned.get(63)
		+ plain.get(7);
}

function objects():Int64
	return #if wasm 0 #else Collector.allocations() #end;

function allocated():Int64
	return #if wasm 0 #else Collector.allocatedBytes() #end;

final FIRST = 1000000;
final ROUNDS = 1000;

function main():Int {
	var kept = Kept(), even = Even(), sources:Array<Source> = [even, Every()], items = [Vec(0.0, 0.0), Vec(0.0, 0.0)];
	var bytes = Bytes.alloc(16);
	bytes.set(8, 9);
	scoped var arena = Arena(1 << 12);
	var sums = [0.0, 0.0, 0.0, 0.0, 0.0], made = objects(), madeBytes = allocated();
	// The first pass makes what the program makes once.
	for (_ in 0...2) {
		var before = objects(),
			beforeBytes = allocated(),
			scalar = 0.0,
			struct_ = 0.0,
			given = 0.0,
			field = 0.0,
			view = 0;
		for (at in FIRST...FIRST + ROUNDS) {
			scalar += scalars(at);
			struct_ += structs(at);
			given += defaults(even, items, at);
			field += fields(kept, at);
			view += views(bytes, arena);
		}
		madeBytes = allocated() - beforeBytes;
		made = objects() - before;
		sums = [scalar, struct_, given, field, view];
	}
	println('$made objects, $madeBytes bytes');
	// Not checked: a live build, as the test driver's first one is, boxes a nullable scalar an interface call passes or returns, so
	// that a reload may replace the class. `DispatchDefaultArgumentsMain` counts those calls in plain builds.
	var before = objects(), over = 0.0;
	for (at in FIRST...FIRST + ROUNDS)
		over += dispatched(sources[at & 1], at);
	println('through an interface: ${objects() - before} objects');
	if (made != 0 || madeBytes != 0)
		return 1;
	// What the values are, worked out without any null.
	if (sums[4] != ROUNDS * (16 + 9 + 4 + 1 + 2 + 3))
		return 2;
	if (items[0].x != ROUNDS * 1.5 || items[1].x != ROUNDS * 1.5 || kept.at.x != ROUNDS * 2)
		return 3;
	if (half(7) != null || half(1000000) != 500000 || root(-1.0) != null || root(null) != null || root(4.0) != 2.0)
		return 4;
	if (wide(7, null) != 7 || wide(7, false) != null || wide(null, true) != 5000000000)
		return 5;
	if (even.next(4) != 200004 || even.next(5) != null || even.next(4, 1, 2) != 3 || sources[1].next(5) != 300000
		|| sources[1].next(5, 6) != 11)
		return 6;
	if (Vec(0.0, 0.0).unit() != null || Vec(3.0, 4.0).unit()?.y != 0.8 || Vec(1.0, 2.0).plus(scale: 3.0).y != 6.0
		|| Vec(1.0, 2.0).plus(Vec(1.0, 1.0), 2.0).x != 3.0)
		return 7;
	if (!changes(kept, items))
		return 8;
	return over > 0 && sums[0] > 0 && sums[1] > 0 && sums[2] > 0 && sums[3] > 0 ? 42 : 9;
}

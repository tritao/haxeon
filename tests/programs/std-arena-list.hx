import std.memory.Arena;
import std.memory.ArenaList;
#if !wasm
import std.memory.Collector;
#end

/** Whether `action` throws an `Exception`. */
function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

/** A byte before a Float, so its layout has padding and an alignment of 8. */
struct Hit {
	public var kind:UInt8;
	public var at:Float;
	public var count:Int;

	@:noGc public function new(kind:UInt8, at:Float, count:Int) {
		this.kind = kind;
		this.at = at;
		this.count = count;
	}
}

/** Pushes `count` values from `first`: the caller's list grows, as a copy is the same list. */
@:noGc function fill(list:ArenaList<Int>, first:Int, count:Int):Void
	for (index in 0...count)
		list.push(first + index);

/** Reads, writes, growth and bounds. */
function basics():Int {
	scoped var arena = Arena(64);
	var list = arena.list<Int>(2);
	if (list.length != 0 || list.capacity != 2 || !list.isEmpty() || list.asSlice().length != 0)
		return 1;
	if (!throws(() -> list.pop()) || !throws(() -> list.get(0)) || !throws(() -> list.set(0, 1)))
		return 2;
	fill(list, 10, 2);
	if (list.length != 2 || list.capacity != 2 || list.isEmpty())
		return 3;
	var before = list.asSlice();
	fill(list, 12, 99);
	if (list.length != 101 || list.capacity != 128)
		return 4;
	for (index in 0...list.length)
		if (list.get(index) != 10 + index)
			return 5;
	// The slice from before stays over the storage left behind.
	list.set(0, -1);
	if (before.length != 2 || before.get(0) != 10 || list.asSlice().get(0) != -1 || list.asSlice().length != 101)
		return 6;
	list.asSlice().set(1, -2);
	if (list.get(1) != -2 || list.pop() != 110 || list.length != 100 || !throws(() -> list.get(100))
		|| !throws(() -> list.set(100, 0)) || !throws(() -> list.get(-1)))
		return 7;
	list.clear();
	if (!list.isEmpty() || list.capacity != 128 || !throws(() -> list.get(0)))
		return 8;
	list.push(5);
	var held = Arena(64);
	if (list.length != 1 || list.get(0) != 5 || !throws(() -> held.list<Int>(-1)))
		return 9;
	return 0;
}

/** Lists that grow in turn keep apart, whatever their values and wherever their chunks. */
function several():Int {
	scoped var arena = Arena(64);
	var hits = arena.list<Hit>(0), bytes = arena.list<UInt8>(0), flags = arena.list<Bool>(1);
	if (hits.capacity != 0 || !hits.isEmpty())
		return 11;
	for (index in 0...1000) {
		var low:UInt8 = cast(index & 255);
		hits.push(Hit(low, index * 0.5, index));
		bytes.push(low);
		flags.push(index % 3 == 0);
	}
	for (index in 0...1000) {
		var hit = hits.get(index);
		if (hit.kind != index & 255 || hit.at != index * 0.5 || hit.count != index || bytes.get(index) != index & 255
			|| flags.get(index) != (index % 3 == 0))
			return 12;
	}
	var last = hits.pop();
	return last.count == 999 && hits.length == 999 ? 0 : 13;
}

/** The primes below `limit`, and their sum and count: a list that grows and one used as a stack. */
@:noGc function primes(arena:Arena, limit:Int):Float {
	var mark = arena.save();
	defer arena.restore(mark);
	var found = arena.list<Int>(0), hits = arena.list<Hit>(4), total = 0.0;
	for (candidate in 2...limit) {
		var prime = true;
		for (index in 0...found.length)
			if (candidate % found.get(index) == 0) {
				prime = false;
				break;
			}
		if (prime)
			found.push(candidate);
	}
	var values = found.asSlice();
	for (index in 0...values.length)
		hits.push(Hit(1, values.get(index), index));
	while (!hits.isEmpty()) {
		var hit = hits.pop();
		total += hit.at + hit.kind;
	}
	return total;
}

/** In an island the list makes no object and takes no byte from the collector, also while the arena grows. */
function island():Int {
	scoped var arena = Arena(64);
	var total = 0.0;
	#if !wasm
	var objects = Collector.allocations(), bytes = Collector.allocatedBytes();
	#end
	for (_ in 0...200)
		total += primes(arena, 500);
	#if !wasm
	var madeBytes = Collector.allocatedBytes() - bytes, madeObjects = Collector.allocations() - objects;
	println('$madeObjects objects, $madeBytes bytes');
	if (madeObjects != 0 || madeBytes != 0)
		return 21;
	#end
	// The 95 primes below 500 add up to 21536.
	return total == 200 * (21536 + 95) && arena.usedBytes() == 0 ? 0 : 22;
}

function main():Int {
	var failed = basics();
	if (failed == 0)
		failed = several();
	if (failed == 0)
		failed = island();
	return failed == 0 ? 42 : failed;
}

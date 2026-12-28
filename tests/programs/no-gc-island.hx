import std.bytes.Bytes;
import std.bytes.BytesView;
import std.fs.Files;
import std.fs.MappedFile;
import std.fs.TempDir;
import std.memory.Arena;
#if !wasm
import std.memory.Collector;
#end

/**
 * `@:noGc` functions (docs/design/NO_GC_ISLANDS.md) run many times, and what the collector's heap was asked for counted around
 * them: no object and no byte. Wasm has no such count: it runs the islands for their results.
 */
struct Particle {
	public var x:Float;
	public var y:Float;
	public var hits:Int;

	@:noGc public function moved(dx:Float, dy:Float):Particle
		return Particle(x + dx, y + dy, hits + 1);

	@:noGc public function joined(other:Particle):Particle {
		var weight = 0.0;
		for (round in 0...2)
			weight += round * 0.5;
		return Particle((x + other.x) * weight, (y + other.y) * weight, hits > other.hits ? hits : other.hits);
	}

	@:noGc public function energy():Float
		return Math.sqrt(x * x + y * y);
}

@:noGc interface Filter {
	function next(input:Float):Float;
}

@:noGc final class LowPass implements Filter {
	var held = 0.0;
	final weight:Float;

	public function new(weight:Float)
		this.weight = weight;

	public function next(input:Float):Float {
		held += (input - held) * weight;
		return held;
	}
}

@:noReturn @:noGc function noParticles():Void
	throw Exception("no particles");

/** Array elements read, written and changed in place. */
@:noGc function step(items:Array<Particle>):Float {
	if (items.length == 0)
		noParticles();
	var total = 0.0;
	for (index in 0...items.length) {
		var item = items[index], moved = item.moved(0.5, -0.5);
		items[index] = moved;
		items[index].hits += 1;
		total += moved.energy();
	}
	return total;
}

/** Scratch memory from an arena. */
@:noGc function scratch(arena:Arena, count:Int):Float {
	var mark = arena.save();
	defer arena.restore(mark);
	var items = arena.alloc<Particle>(count),
		order = arena.alloc<Int>(count),
		weights = arena.alloc<Float>(count),
		bytes = arena.allocBytes(count);
	for (index in 0...count) {
		items.set(index, Particle(index, 1.0, 0));
		order.set(index, count - 1 - index);
		weights.set(index, 0.25);
		bytes.set(index, 1);
	}
	var total = 0.0;
	for (index in 0...count)
		total += items.get(order.get(index)).x * weights.get(index) * bytes.get(index);
	return total;
}

/** An arena that grows to small and large chunks, gives them back, grows again and ends. */
@:noGc function grows(arena:Arena):Int {
	var small = arena.allocBytes(1000), total = 0;
	small.fill(1);
	total += small.get(999);
	for (round in 0...8) {
		var large = arena.alloc<Int>(50000 << (round & 3));
		large.set(large.length - 1, round);
		total += large.get(large.length - 1) + large.get(0);
	}
	arena.reset();
	total += arena.alloc<Float>(100000).length;
	arena.trim();
	total += arena.alloc<Particle>(100000).length;
	arena.dispose();
	return total;
}

/** Bytes read in place, a mapped file's or an arena's. */
@:noGc function checksum(view:BytesView):Int {
	var sum = 0, at = 0;
	while (at <= view.length - 4) {
		sum = sum * 31 + view.getInt32(at);
		at += 4;
	}
	return sum;
}

@:noGc function filtered(filter:Filter, data:Bytes):Float {
	var last = 0.0;
	for (at in 0...data.length)
		last = filter.next(data.get(at));
	return last;
}

/** Views and allocations whose range or alignment is left out or given. */
@:noGc function defaults(file:MappedFile, data:Bytes, arena:Arena, count:Null<Int>):Int {
	var mark = arena.save();
	defer arena.restore(mark);
	var bytes = arena.allocBytes(count ?? 32, 64);
	bytes.setBytes(0, data.view(4, 8));
	return file.view().length + file.view(200).length + file.view(1,
		2).get(1) + data.view().length + data.view(250).length
		+ bytes.get(1) + arena.allocBytes(5).length;
}

enum Pace {
	Rest;
	Walk;
	Run;
}

/** A step's pace, or the index of the particle that has none. */
@:noGc function paceOf(items:Array<Particle>, index:Int):Result<Pace, Int> {
	var energy = items[index].energy();
	return energy < 0.0 ? Err(index) : Ok(energy < 1.0 ? Rest : energy < 1e6 ? Walk : Run);
}

/** Results taken apart by `try`, and enum values without a payload matched. */
@:noGc function paces(items:Array<Particle>):Result<Int, Int> {
	var total = 0;
	for (index in 0...items.length)
		total += switch try paceOf(items, index) {
			case Rest: 0;
			case Walk: 1;
			case Run: 2;
		};
	return Ok(total);
}

/** A struct local replaced by a method's result in a loop, and a method that takes and returns a struct called on an element. */
@:noGc function gathered(items:Array<Particle>):Particle {
	var sum = Particle(0.0, 0.0, 0);
	for (index in 0...items.length)
		sum = sum.joined(items[index].joined(sum));
	return sum;
}

/** The islands calling one another. */
@:noGc function frame(items:Array<Particle>, arena:Arena, file:MappedFile, filter:Filter, data:Bytes):Float {
	var view = file.view();
	if (defaults(file, data, arena, null) != 256 + 56 + 2 + 256 + 6 + 5 + 5
		|| defaults(file, data, arena, 100000) != 586)
		return Math.NaN;
	switch paces(items) {
		case Ok(total) if (total <= items.length):
		case _: return Math.NaN;
	}
	return gathered(items).x * 0.0 + step(items) + scratch(arena, 64) + (checksum(view) & 15) + filtered(filter, data);
}

function objectCount():Int64
	return #if wasm 0 #else Collector.allocations() #end;

function byteCount():Int64
	return #if wasm 0 #else Collector.allocatedBytes() #end;

function main():Int {
	var items = [for (index in 0...32) Particle(index, index, 0)];
	// The first chunk is memory of the system's from 64 KiB on.
	scoped var arena = Arena(1 << 16);
	var data = Bytes.alloc(256);
	for (at in 0...data.length)
		data.set(at, at);
	scoped var directory = TempDir.create().unwrap();
	var path = directory.path.join("island.bin");
	Files.write(path, data).unwrap();
	scoped var file = MappedFile.openRead(path).unwrap();
	var filter = LowPass(0.5), total = 0.0;

	var objects = objectCount(), bytes = byteCount();
	for (_ in 0...1000)
		total += frame(items, arena, file, filter, data);
	var madeBytes = byteCount() - bytes, madeObjects = objectCount() - objects;

	println('$madeObjects objects, $madeBytes bytes');
	if (madeObjects != 0 || madeBytes != 0)
		return 1;
	// Making an arena takes objects from the collector; growing it does not, however often.
	var growing = [for (_ in 0...20) Arena(64)], grown = 0;
	objects = objectCount();
	bytes = byteCount();
	for (index in 0...growing.length)
		grown += grows(growing[index]);
	madeBytes = byteCount() - bytes;
	madeObjects = objectCount() - objects;
	println('growing: $madeObjects objects, $madeBytes bytes');
	if (madeObjects != 0 || madeBytes != 0 || grown != 20 * (1 + 28 + 200000))
		return 5;
	if (items[0].hits != 2000 || arena.usedBytes() != 0)
		return 2;
	// A misuse still says so: the throw ends the island.
	try {
		_ = scratch(arena, -1);
		return 3;
	} catch (_:Exception) {}
	return total > 0 ? 42 : 4;
}

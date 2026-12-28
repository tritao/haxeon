import std.bytes.Bytes;
import std.fs.Files;
import std.fs.MappedFile;
import std.fs.TempDir;
import std.memory.Arena;
import std.memory.Collector;

/**
 * `@:noGc` functions (docs/design/NO_GC_ISLANDS.md) run many times, and what the collector's heap was asked for counted around
 * them: no object and no byte.
 */
struct Particle {
	public var x:Float;
	public var y:Float;
	public var hits:Int;

	@:noGc public function moved(dx:Float, dy:Float):Particle
		return Particle(x + dx, y + dy, hits + 1);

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

/** Scratch memory from an arena that has it. */
@:noGc function scratch(arena:Arena, count:Int):Float {
	var mark = arena.save();
	defer arena.restore(mark);
	var items = arena.take<Particle>(count), order = arena.takeInts(count), weights = arena.takeFloats(count);
	for (index in 0...count) {
		items.set(index, Particle(index, 1.0, 0));
		order.set(index, count - 1 - index);
		weights.set(index, 0.25);
	}
	var total = 0.0;
	for (index in 0...count)
		total += items.get(order.get(index)).x * weights.get(index);
	return total;
}

/** A mapped file, read in place. */
@:noGc function checksum(view:MappedView):Int {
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

/** The islands calling one another. */
@:noGc function frame(items:Array<Particle>, arena:Arena, view:MappedView, filter:Filter, data:Bytes):Float
	return step(items) + scratch(arena, 64) + (checksum(view) & 15) + filtered(filter, data);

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

	var objects = Collector.allocations(), bytes = Collector.allocatedBytes();
	for (_ in 0...1000)
		total += frame(items, arena, file.view(), filter, data);
	var madeBytes = Collector.allocatedBytes() - bytes, madeObjects = Collector.allocations() - objects;

	println('$madeObjects objects, $madeBytes bytes');
	if (madeObjects != 0 || madeBytes != 0)
		return 1;
	if (items[0].hits != 2000 || arena.usedBytes() != 0)
		return 2;
	// A misuse still says so: the throw ends the island.
	try {
		_ = scratch(arena, 1 << 20);
		return 3;
	} catch (_:Exception) {}
	return total > 0 ? 42 : 4;
}

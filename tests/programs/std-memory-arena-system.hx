import std.fs.Files;
import std.fs.Path;
import std.memory.Arena;
import std.memory.Collector;

/** Whether `action` throws an `Exception`. */
function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

/** The process's resident memory in MB, or -1 where the system has no /proc. */
function resident():Int {
	switch Files.readText(Path.of("/proc/self/status")) {
		case Ok(text):
			for (line in text.lines())
				if (line.startsWith("VmRSS:"))
					return Int.parse(line.utf8Bytes().drop(6).trim().split(" ")[0]).unwrap() >> 10;
		case Err(_):
	}
	return -1;
}

/**
 * `arena.trim()` out of the caller's sight: a view may not be read after it where the compiler sees the call (E1037), and this
 * test reads one to see that it is outside its chunk.
 */
function shrink(arena:Arena):Void
	arena.trim();

/** `arena.reset()`, likewise. */
function restart(arena:Arena):Void
	arena.reset();

/** Allocates 128 MiB in 1 MiB pieces and writes every page of it. */
function fill(arena:Arena):ArenaSlice<UInt8> {
	var last = arena.allocBytes(1 << 20);
	last.fill(1);
	for (_ in 1...128) {
		last = arena.allocBytes(1 << 20);
		last.fill(1);
	}
	return last;
}

/** A slice of an arena nothing else holds, in its first chunk or one it grew by. */
function orphan(capacity:Int, count:Int):ArenaSlice<Int> {
	var made = Arena(capacity).alloc<Int>(count);
	for (index in 0...count)
		made.set(index, index * 3);
	return made;
}

/** Whether a view keeps the memory of a dropped arena, small and large, over collections and other arenas' chunks. */
function keepsDropped():Bool {
	var small = orphan(64, 16), grown = orphan(64, 5000), large = orphan(1 << 17, 30000).asView();
	for (_ in 0...20) {
		for (_ in 0...50)
			orphan(64, 16).set(0, -1);
		Collector.collectFully();
	}
	for (index in 0...16)
		if (small.get(index) != index * 3)
			return false;
	for (index in 0...5000)
		if (grown.get(index) != index * 3)
			return false;
	for (index in 0...30000)
		if (large.getInt32(index << 2) != index * 3)
			return false;
	return true;
}

/** Large chunks: zero when made, reused after a reset, gone at once when given back, and never the collector's. */
function main():Int {
	resident();
	Collector.collectFully();
	var base = resident(),
		heap = Collector.heapBytes(),
		collections = Collector.collections(),
		allocated = Collector.allocatedBytes();
	var measured = base >= 0;
	var arena = new Arena(65536);
	var view = fill(arena);
	if (measured && resident() - base < 120)
		return 1;
	restart(arena);
	// Only the first chunk stays resident, and the arena keeps its capacity.
	if (measured && resident() - base > 8 || arena.capacityBytes() < 128 << 20)
		return 2;
	var again = fill(arena);
	if (again.get(0) != 1 || again.get(again.length - 1) != 1 || measured && resident() - base < 120)
		return 3;
	shrink(arena);
	if (measured && resident() - base > 8 || arena.capacityBytes() != 65536)
		return 4;
	// A view of a chunk given back is outside it rather than over memory that is gone.
	var threw = false;
	try {
		view.get(0);
	} catch (_:Exception) {
		threw = true;
	}
	if (!threw)
		return 5;
	view = fill(arena);
	arena.dispose();
	if (measured && resident() - base > 8 || !throws(() -> arena.allocBytes(1)))
		return 6;
	// 384 MiB went through the arena: no collection, no heap growth, and next to nothing allocated from the collector.
	if (Collector.collections() != collections || Collector.heapBytes() - heap > 1 << 20
		|| Collector.allocatedBytes() - allocated > 1 << 20)
		return 7;
	// Fresh memory is zero, whatever a chunk of this size held before.
	var fresh = new Arena(1 << 20);
	var ints = fresh.alloc<Int>(1 << 18);
	for (index in 0...ints.length)
		if (ints.get(index) != 0)
			return 8;
	fresh.dispose();
	// Arenas dropped without a dispose do not pile up: past 256 MiB a chunk brings the collection that finds them.
	for (_ in 0...40) {
		var dropped = new Arena(32 << 20);
		dropped.allocBytes(32 << 20).fill(1);
	}
	if (measured && resident() - base > 400)
		return 9;
	return keepsDropped() ? 42 : 10;
}

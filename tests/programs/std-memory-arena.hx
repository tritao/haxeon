import std.bytes.Bytes;
import std.memory.Arena;

/** Whether `action` throws an `Exception`. */
function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

/**
 * `arena.reset()` and `arena.dispose()` out of the caller's sight: a view may not be read after them where the compiler sees the
 * call (E1037), and these tests read one to see what it finds.
 */
function restart(arena:Arena):Void
	arena.reset();

function finish(arena:Arena):Void
	arena.dispose();

/** Gives back every chunk but the first, and fills the second again with a smaller one. */
function regrown(arena:Arena):Void {
	arena.trim();
	arena.allocBytes(100);
}

/** Bump allocation and alignment in one chunk, and the views' reads, writes and bounds. */
function bumpAndAlign():Int {
	var arena = new Arena(64);
	if (arena.usedBytes() != 0 || arena.capacityBytes() != 64)
		return 1;
	var bytes = arena.allocBytes(3, 1);
	var words = arena.allocBytes(8);
	var ints = arena.alloc<Int>(2);
	var floats = arena.alloc<Float>(1);
	// 3 bytes, padding to 8, 8 bytes, 2 ints at 16, floats at 24.
	if (bytes.length != 3 || words.length != 8 || ints.length != 2 || floats.length != 1 || arena.usedBytes() != 32)
		return 2;
	bytes.set(0, 0xFF);
	bytes.set(2, 7);
	words.setStruct(4, -5);
	words.setStruct(0, 2.5);
	ints.set(0, 123456789);
	ints.set(1, -1);
	floats.set(0, 0.25);
	if (bytes.get(0) != 0xFF || bytes.get(1) != 0 || bytes.get(2) != 7 || words.asView().getFloat64(0) != 2.5
		|| ints.get(0) != 123456789 || ints.get(1) != -1 || floats.get(0) != 0.25)
		return 3;
	words.setStruct(4, -5);
	if (words.asView().getInt32(4) != -5)
		return 4;
	// Each view is bounded by its own length, not its chunk's.
	if (!throws(() -> bytes.get(3)) || !throws(() -> bytes.set(-1, 0)) || !throws(() -> words.asView().getInt32(5))
		|| !throws(() -> words.asView().getFloat64(1)) || !throws(() -> ints.get(2)) || !throws(() -> ints.set(-1, 0))
		|| !throws(() -> floats.get(1)) || !throws(() -> floats.set(1, 0)))
		return 5;
	// A neighbour's bytes are untouched by the checked writes above.
	if (bytes.get(2) != 7 || ints.get(0) != 123456789)
		return 6;
	var aligned = arena.allocBytes(1, 16);
	if (arena.usedBytes() != 33 || aligned.length != 1)
		return 7;
	var empty = arena.allocBytes(0);
	if (empty.length != 0 || !throws(() -> empty.get(0)))
		return 8;
	if (!throws(() -> arena.allocBytes(1, 3)) || !throws(() -> arena.allocBytes(1, 0))
		|| !throws(() -> arena.allocBytes(1, 8192)) || !throws(() -> arena.allocBytes(-1))
		|| !throws(() -> arena.alloc<Int>(-1)) || !throws(() -> arena.alloc<Float>(0x7FFFFFFF)))
		return 9;
	if (!throws(() -> new Arena(0)) || !throws(() -> new Arena(-4)))
		return 10;
	return 0;
}

/** The byte view's whole-view operations. */
function byteViews():Int {
	var arena = new Arena();
	var view = arena.allocBytes(16);
	view.fill(0xAB);
	var inner = view.slice(4, 8);
	inner.setStruct(0, 0x01020304);
	if (view.get(4) != 4 || view.get(7) != 1 || view.get(3) != 0xAB || view.get(12) != 0xAB)
		return 11;
	if (!throws(() -> view.slice(10, 7)) || !throws(() -> inner.get(8))
		|| !throws(() -> inner.setStruct(1, 0.5)) || !throws(() -> inner.setStruct(-1, 0)))
		return 12;
	var source = Bytes.alloc(4);
	source.set(0, 9);
	source.set(3, 10);
	view.setBytes(12, source.view());
	if (view.get(12) != 9 || view.get(15) != 10 || !throws(() -> view.setBytes(13, source.view())))
		return 13;
	var copy = view.asView().toBytes();
	view.set(0, 1);
	if (copy.length != 16 || copy.get(0) != 0xAB || copy.get(15) != 10)
		return 14;
	var ints = arena.alloc<Int>(5);
	ints.fill(-3);
	var floats = arena.alloc<Float>(3);
	floats.fill(1.5);
	if (ints.get(4) != -3 || floats.get(2) != 1.5)
		return 15;
	arena.dispose();
	return 0;
}

/** Chunks double from the last one's capacity; an allocation larger than that gets one of its own size. */
function growth():Int {
	var arena = new Arena(64);
	var first = arena.alloc<Int>(16);
	first.set(15, 15);
	// 64 bytes fill the first chunk; the next is 128.
	var second = arena.allocBytes(100);
	second.set(99, 99);
	if (arena.capacityBytes() != 64 + 128 || arena.usedBytes() != 164)
		return 21;
	// 1000 bytes is more than the next standard chunk (256): a chunk of exactly 1000.
	var large = arena.allocBytes(1000);
	large.set(999, 42);
	if (arena.capacityBytes() != 64 + 128 + 1000 || arena.usedBytes() != 1164)
		return 22;
	// The next is twice that.
	var third = arena.allocBytes(200);
	if (arena.capacityBytes() != 64 + 128 + 1000 + 2000 || arena.usedBytes() != 1364)
		return 23;
	third.set(0, 1);
	if (first.get(15) != 15 || second.get(99) != 99 || large.get(999) != 42)
		return 24;
	var huge = new Arena();
	var big = huge.allocBytes(5 * 1024 * 1024 + 3);
	big.set(big.length - 1, 77);
	if (big.get(big.length - 1) != 77 || huge.capacityBytes() != 65536 + 5 * 1024 * 1024 + 3)
		return 25;
	huge.dispose();
	// Large chunks double too.
	var doubling = new Arena(1 << 20);
	doubling.allocBytes(1 << 20);
	doubling.allocBytes(1);
	doubling.allocBytes((2 << 20) - 1, 1);
	doubling.allocBytes(1);
	doubling.allocBytes((4 << 20) - 1, 1);
	doubling.allocBytes(1);
	if (doubling.capacityBytes() != (1 + 2 + 4 + 8) << 20)
		return 26;
	doubling.dispose();
	return 0;
}

/** Nested scopes: `restore` gives back what was allocated after a mark, and the memory is reused. */
function scopes():Int {
	var arena = new Arena(64);
	var outer = arena.alloc<Int>(2);
	outer.set(0, 1);
	var start = arena.save();
	var a = arena.alloc<Int>(4);
	a.set(0, 10);
	var inner = arena.save();
	var b = arena.allocBytes(200);
	b.set(0, 20);
	if (arena.usedBytes() != 8 + 16 + 200)
		return 31;
	arena.restore(inner);
	if (arena.usedBytes() != 24)
		return 32;
	// The same memory again: the inner scope's view sees the new allocation's writes.
	var again = arena.allocBytes(200);
	again.set(0, 21);
	if (b.get(0) != 21 || arena.capacityBytes() != 64 + 200)
		return 33;
	arena.restore(start);
	if (arena.usedBytes() != 8 || outer.get(0) != 1)
		return 34;
	// `inner` is ahead of the position now: a scope already ended.
	if (!throws(() -> arena.restore(inner)))
		return 35;
	var reused = arena.alloc<Int>(4);
	reused.set(0, 11);
	if (a.get(0) != 11)
		return 36;
	// Restoring to where the arena is gives back nothing.
	var here = arena.save();
	arena.restore(here);
	arena.restore(here);
	if (arena.usedBytes() != 24)
		return 37;
	// A scope whose chunk a restore left, and later allocations passed over, has ended.
	arena.restore(start);
	var left = arena.allocBytes(100);
	var leftMark = arena.save();
	arena.allocBytes(8);
	if (arena.usedBytes() != 8 + 112)
		return 39;
	arena.restore(start);
	// 210 bytes fit neither the first chunk's rest nor the 200-byte chunk: a chunk of its own after it, twice the last.
	arena.allocBytes(210);
	if (arena.usedBytes() != 8 + 210 || arena.capacityBytes() != 64 + 200 + 400
		|| !throws(() -> arena.restore(leftMark)))
		return 40;
	// Nor does entering that chunk again reopen the scope, though the mark is behind the position there.
	arena.restore(start);
	arena.allocBytes(150);
	if (left.length != 100 || arena.usedBytes() != 8 + 150 || !throws(() -> arena.restore(leftMark)))
		return 30;
	arena.restore(start);
	if (arena.usedBytes() != 8)
		return 29;
	var other = new Arena(64);
	if (!throws(() -> other.restore(start)))
		return 38;
	other.dispose();
	return 0;
}

/** `reset` starts over in the first chunk and keeps the others; `trim` drops them. */
function resetAndTrim():Int {
	var arena = new Arena(64);
	var first = arena.alloc<Int>(4);
	var mark = arena.save();
	for (_ in 0...20)
		arena.allocBytes(60);
	var capacity = arena.capacityBytes();
	if (capacity <= 64)
		return 81;
	restart(arena);
	if (arena.usedBytes() != 0 || arena.capacityBytes() != capacity)
		return 82;
	var reused = arena.alloc<Int>(4);
	reused.set(3, 5);
	if (first.get(3) != 5)
		return 83;
	// A mark saved before a reset is no longer a scope.
	if (!throws(() -> arena.restore(mark)))
		return 84;
	// The same allocations again fit the chunks kept.
	for (_ in 0...20)
		arena.allocBytes(60);
	if (arena.capacityBytes() != capacity)
		return 85;
	arena.trim();
	if (arena.capacityBytes() != 64 || arena.usedBytes() != 0)
		return 86;
	arena.allocBytes(64);
	arena.allocBytes(1);
	if (arena.capacityBytes() != 64 + 128)
		return 87;
	return 0;
}

/** Two reads of one view with the end of its arena between: what the first found of the chunk does not hold for the second. */
function readsAround(arena:Arena, end:Arena->Void):Int {
	var ints = arena.alloc<Int>(20000);
	ints.set(1, 7);
	var before = ints.get(1);
	end(arena);
	return before + ints.get(1);
}

/** `readsAround` through the `BytesView` of the values: in an optimized build its second read gave 0. */
function viewReadAround(arena:Arena):Int {
	var ints = arena.alloc<Int>(20000);
	ints.set(1, 7);
	var view = ints.asView(), before = view.getInt32(4);
	finish(arena);
	return before + view.getInt32(4);
}

/** `viewReadAround` with a read of each kind. */
function viewReadsAround(arena:Arena, kind:Int, end:Arena->Void):Int {
	var ints = arena.alloc<Int>(20000);
	ints.set(1, 7);
	var view = ints.asView();
	switch kind {
		case 0:
			var before = view.get(4);
			end(arena);
			return before + view.get(4);
		case 1:
			var before = view.getInt32(4);
			end(arena);
			return before + view.getInt32(4);
		case 2:
			var before = view.getUInt16(4) + view.getInt16(4);
			end(arena);
			return before + view.getUInt16(4) + view.getInt16(4);
		case 3:
			var before = view.getInt64(0);
			end(arena);
			return (before + view.getInt64(0)).low;
		case 4:
			var before = view.getFloat32(4);
			end(arena);
			return before + view.getFloat32(4) > 0 ? 1 : 0;
		case 5:
			var before = view.getFloat64(0);
			end(arena);
			return before + view.getFloat64(0) > 0 ? 1 : 0;
		case 6:
			var before = view.getStruct<Int>(4);
			end(arena);
			return before + view.getStruct<Int>(4);
		case 7:
			var before = view.toBytes().length;
			end(arena);
			return before + view.toBytes().length;
		case 8:
			var before = view.getString(4, 1).byteLength();
			end(arena);
			return before + view.getString(4, 1).byteLength();
		default:
			var target = Bytes.alloc(8);
			view.copyTo(0, target, 0, 8);
			end(arena);
			view.copyTo(0, target, 0, 8);
			return target.get(4);
	}
}

/** `readsAround` with writes that do not go through `ArenaSlice.set`. */
function writesAround(arena:Arena, kind:Int, end:Arena->Void):Void {
	var ints = arena.alloc<Int>(20000);
	switch kind {
		case 0:
			ints.setStruct(4, 7);
			end(arena);
			ints.setStruct(4, 8);
		case 1:
			ints.setStruct(8, 7.0);
			end(arena);
			ints.setStruct(8, 8.0);
		case 2:
			var source = Bytes.alloc(8);
			ints.setBytes(0, source.view());
			end(arena);
			ints.setBytes(0, source.view());
		default:
			ints.clear();
			end(arena);
			ints.clear();
	}
}

/**
 * A loop over 100 values which calls `end` on its arena after the 50th access: the 51st throws. A release build asks once before a loop
 * whether the chunk is held only when nothing in it may give the chunk back. `done[0]` counts the accesses made.
 */
function endsMidLoop(arena:Arena, kind:Int, end:Arena->Void, done:Array<Int>):Int {
	var ints = arena.alloc<Int>(20000), sum = 0;
	switch kind {
		case 0:
			for (index in 0...100) {
				sum += ints.get(index);
				done[0]++;
				if (index == 49)
					end(arena);
			}
		case 1:
			for (index in 0...100) {
				ints.set(index, index);
				done[0]++;
				if (index == 49)
					end(arena);
			}
		case 2:
			for (index in 0...100) {
				ints.set(index, ints.get(index) + 1);
				done[0]++;
				if (index == 49)
					end(arena);
			}
		case 3:
			var view = ints.asView();
			for (index in 0...100) {
				sum += view.get(index);
				done[0]++;
				if (index == 49)
					end(arena);
			}
		default:
			// The inner loop gives nothing back, so it may ask once each time it is entered, but not once for all.
			for (row in 0...10) {
				for (index in 0...10)
					sum += ints.get(row * 10 + index);
				done[0] += 10;
				if (row == 4)
					end(arena);
			}
	}
	return sum;
}

/** `endsMidLoop` with calls the compiler sees through: `finish`, which it may inline, and one that disposes only in time. */
function finishesMidLoop(arena:Arena, done:Array<Int>):Int {
	var ints = arena.alloc<Int>(20000), sum = 0;
	for (index in 0...100) {
		sum += ints.get(index);
		done[0]++;
		finishAt(arena, index, 49);
	}
	return sum;
}

function finishAt(arena:Arena, index:Int, last:Int):Void
	if (index == last)
		finish(arena);

/** Computes a number from two; its loop keeps it a call. */
function scrambled(value:Int, seed:Int):Int {
	var result = value * 31 + seed;
	while (result > 1000)
		result = (result >>> 1) ^ (result & 7);
	return result;
}

/** A loop whose only call is a function that does nothing to any memory: the arena is asked for once, and the sum is the same. */
function sumOfScrambled(ints:ArenaSlice<Int>):Int {
	var sum = 0;
	for (index in 0...ints.length)
		sum += scrambled(ints.get(index), index);
	return sum;
}

/** Calls, some calls away, a function that disposes `arena` once `left` is 0. */
function countDown(arena:Arena, left:Int):Int {
	var turns = 0;
	while (turns < 3)
		turns++;
	return left == 0 ? endDeep(arena, 2) : turns;
}

function endDeep(arena:Arena, depth:Int):Int {
	if (depth > 0)
		return endDeep(arena, depth - 1) + 1;
	arena.dispose();
	return 0;
}

function countsDownMidLoop(arena:Arena, done:Array<Int>):Int {
	var ints = arena.alloc<Int>(20000), sum = 0;
	for (index in 0...100) {
		sum += ints.get(index);
		done[0]++;
		sum += countDown(arena, 49 - index);
	}
	return sum;
}

/** The sum of a loop whose callee allocates, from an arena nothing else holds: a collection must not take it. */
function sumWhileCalleeAllocates():Int {
	var ints = filled(), sum = 0;
	for (index in 0...ints.length)
		sum += ints.get(index) + madeLength(index);
	return sum;
}

function madeLength(index:Int):Int {
	var made:Array<Array<Int>> = [];
	for (turn in 0...2)
		made.push([index, turn]);
	return made.length - 2;
}

/** The sum of a loop that gives nothing back and allocates on the way, from an arena nothing else holds. */
function sumWhileAllocating():Int {
	var ints = filled(), sum = 0;
	var kept:Array<Array<Int>> = [];
	for (index in 0...ints.length) {
		sum += ints.get(index);
		kept = [[index, sum]];
	}
	return sum + kept.length;
}

function filled():ArenaSlice<Int> {
	var ints = new Arena(1 << 20).alloc<Int>(200000);
	for (index in 0...ints.length)
		ints.set(index, 1);
	return ints;
}

/** A disposed arena throws on use; disposing again does nothing; a view of one throws too. */
function disposal():Int {
	var arena = new Arena(64);
	var view = arena.alloc<Int>(2);
	view.set(1, 8);
	var mark = arena.save();
	finish(arena);
	if (!arena.isDisposed())
		return 51;
	finish(arena);
	if (!throws(() -> arena.allocBytes(1)) || !throws(() -> arena.allocBytes(0)) || !throws(() -> arena.alloc<Int>(0))
		|| !throws(() -> arena.alloc<Float>(1)) || !throws(() -> arena.save()) || !throws(() -> arena.restore(mark))
		|| !throws(() -> arena.reset()) || !throws(() -> arena.trim()) || !throws(() -> arena.usedBytes())
		|| !throws(() -> arena.capacityBytes()))
		return 52;
	#if !wasm
	if (!throws(() -> view.get(1)) || !throws(() -> view.set(1, 0)) || view.length != 2)
		return 53;
	if (!throws(() -> _ = readsAround(new Arena(64), finish)) || !throws(() -> _ = readsAround(new Arena(64), regrown)))
		return 55;
	if (!throws(() -> _ = viewReadAround(new Arena(64))))
		return 56;
	for (kind in 0...10)
		if (!throws(() -> _ = viewReadsAround(new Arena(64), kind, finish))
			|| !throws(() -> _ = viewReadsAround(new Arena(64), kind, regrown)))
			return 100 + kind;
	for (kind in 0...4)
		if (!throws(() -> writesAround(new Arena(64), kind, finish))
			|| !throws(() -> writesAround(new Arena(64), kind, regrown)))
			return 110 + kind;
	for (kind in 0...5)
		for (end in [finish, regrown]) {
			var done = [0];
			if (!throws(() -> _ = endsMidLoop(new Arena(64), kind, end, done)) || done[0] != 50)
				return 120 + kind;
		}
	var done = [0];
	if (!throws(() -> _ = finishesMidLoop(new Arena(64), done)) || done[0] != 50)
		return 125;
	done = [0];
	if (!throws(() -> _ = countsDownMidLoop(new Arena(64), done)) || done[0] != 50)
		return 127;
	#end
	if (sumWhileAllocating() != 200001)
		return 126;
	if (sumWhileCalleeAllocates() != 200000)
		return 128;
	var numbers = new Arena(1 << 12).alloc<Int>(500), expected = 0;
	for (index in 0...numbers.length) {
		numbers.set(index, index * 7);
		expected += scrambled(index * 7, index);
	}
	if (sumOfScrambled(numbers) != expected)
		return 129;
	var scopedUsed = 0;
	{
		scoped var scratch = new Arena(64);
		scratch.allocBytes(10);
		scopedUsed = scratch.usedBytes();
	}
	return scopedUsed == 10 ? 0 : 54;
}

/** One round of a frame's scratch work: a few views, filled and summed. */
function frame(arena:Arena, round:Int):Float {
	arena.reset();
	var ints = arena.alloc<Int>(256);
	var floats = arena.alloc<Float>(128);
	var mark = arena.save();
	var scratch = arena.allocBytes(3000, 16);
	for (index in 0...ints.length)
		ints.set(index, index + round);
	for (index in 0...floats.length)
		floats.set(index, ints.get(index) * 0.5);
	scratch.set(2999, cast(round, UInt8));
	arena.restore(mark);
	var sum = 0.0;
	for (index in 0...floats.length)
		sum += floats.get(index);
	return sum + scratch.get(2999);
}

/**
 * A loop that allocates and resets keeps its chunks after the first round, and allocates nothing from the collector.
 */
function steadyState():Int {
	var arena = new Arena(4096);
	var total = frame(arena, 0);
	var capacity = arena.capacityBytes();
	#if !wasm
	var before = std.memory.Collector.allocations();
	#end
	for (round in 1...2000)
		total += frame(arena, round & 255);
	#if !wasm
	if (std.memory.Collector.allocations() - before != 0)
		return 61;
	#end
	if (arena.capacityBytes() != capacity || total <= 0)
		return 62;
	arena.dispose();
	return 0;
}

function main():Int {
	for (check in [bumpAndAlign, byteViews, growth, scopes, resetAndTrim, disposal, steadyState]) {
		var failure = check();
		if (failure != 0)
			return failure;
	}
	return 42;
}

import std.bytes.Bytes;
import std.bytes.BytesView;
import std.memory.Arena;

// Loops over arena slices, byte views and arrays, whose checks a release build leaves out where the loop proves them and makes once
// before the loop where they give the same answer each time. Each access outside still throws, at the iteration it did.

/** How far a loop got before it threw. */
var reached = 0;

function throws(action:() -> Void):Bool {
	reached = 0;
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

/** Out of the caller's sight, as reading a view after it is an error (E1037) where the compiler sees the call. */
function finish(arena:Arena):Void
	arena.dispose();

function sum(values:ArenaSlice<Int>):Int {
	var total = 0;
	for (index in 0...values.length)
		total += values.get(index);
	return total;
}

function sumTo(values:ArenaSlice<Int>, count:Int):Int {
	var total = 0;
	for (index in 0...count) {
		total += values.get(index);
		reached = index + 1;
	}
	return total;
}

function sumFrom(values:ArenaSlice<Int>, start:Int):Int {
	var total = 0;
	for (index in start...values.length) {
		total += values.get(index);
		reached++;
	}
	return total;
}

/** Up to and with the length: one too far. */
function sumThrough(values:ArenaSlice<Int>):Int {
	var total = 0, index = 0;
	while (index <= values.length) {
		total += values.get(index);
		reached = ++index;
	}
	return total;
}

function sumDown(values:ArenaSlice<Int>, stop:Int):Int {
	var total = 0, index = values.length - 1;
	while (index >= stop) {
		total += values.get(index);
		index--;
		reached++;
	}
	return total;
}

function sumBy(values:ArenaSlice<Int>, step:Int):Int {
	var total = 0, index = 0;
	while (index != values.length) {
		total += values.get(index);
		index += step;
		reached++;
	}
	return total;
}

/** Counts an index past the greatest Int, where it is negative. */
function overflows(values:ArenaSlice<Int>):Int {
	var index = 0x7FFFFFFE, total = 0;
	while (index != 5) {
		if (index < 0)
			total += values.get(index);
		index++;
		reached++;
	}
	return total;
}

/** Copies as many values as the shorter has. */
function copy(from:ArenaSlice<Int>, to:ArenaSlice<Int>):Void {
	var count = from.length < to.length ? from.length : to.length;
	for (index in 0...count)
		to.set(index, from.get(index));
}

function copyAll(from:ArenaSlice<Int>, to:ArenaSlice<Int>):Void
	for (index in 0...from.length) {
		to.set(index, from.get(index));
		reached = index + 1;
	}

/** Counts each iteration before it reads, so that a throw moved before the loop would show. */
function countsThenReads(values:ArenaSlice<Int>):Int {
	var total = 0;
	for (index in 0...values.length) {
		reached++;
		total += values.get(index);
	}
	return total;
}

function sumBytes(view:BytesView):Int {
	var total = 0;
	for (position in 0...view.length)
		total += view.get(position);
	return total;
}

/** Four bytes at each position: the last ones reach over the end. */
function sumWords(view:BytesView, count:Int):Int {
	var total = 0;
	for (position in 0...count) {
		total += view.getInt32(position);
		reached = position + 1;
	}
	return total;
}

function pairs(values:Array<Int>):Int {
	var total = 0;
	for (first in 0...values.length)
		for (second in first + 1...values.length)
			total += values[first] * values[second];
	return total;
}

/** The inner loop starts after the last value of the outer one, whose own limit is not the array's length. */
function pairsTo(values:Array<Int>, count:Int):Int {
	var total = 0;
	for (first in 0...count)
		for (second in first + 1...count) {
			total += values[second];
			reached = second;
		}
	return total;
}

function slices():Int {
	var arena = new Arena(256);
	var values = arena.alloc<Int>(5), other = arena.alloc<Int>(3), none = arena.alloc<Int>(0);
	for (index in 0...values.length)
		values.set(index, index + 1);
	other.fill(9);
	if (sum(values) != 15 || sum(none) != 0 || sumTo(values, 3) != 6 || sumTo(values, -1) != 0
		|| sumFrom(values, 2) != 12)
		return 1;
	if (sumDown(values, 0) != 15 || sumBy(values, 1) != 15)
		return 2;
	if (!throws(() -> sumTo(values, 6)) || reached != 5)
		return 3;
	if (!throws(() -> sumFrom(values, -1)) || reached != 0)
		return 4;
	if (!throws(() -> sumThrough(values)) || reached != 5)
		return 5;
	if (!throws(() -> sumDown(values, -1)) || reached != 5)
		return 6;
	if (!throws(() -> sumBy(values, 2)) || reached != 3)
		return 7;
	if (!throws(() -> overflows(values)) || reached != 2)
		return 8;
	if (!throws(() -> copyAll(values, other)) || reached != 3 || other.get(2) != 3)
		return 9;
	other.fill(0);
	copy(values, other);
	if (sum(other) != 6)
		return 10;
	finish(arena);
	// Nothing is read of no values, so nothing throws; the first read of one does.
	if (throws(() -> sum(none)) || throws(() -> sumTo(values, 0)) || throws(() -> sumFrom(values, 5)))
		return 11;
	#if !wasm
	if (!throws(() -> sum(values)) || !throws(() -> sumTo(values, 2)) || reached != 0)
		return 12;
	if (!throws(() -> countsThenReads(values)) || reached != 1)
		return 13;
	#end
	return 0;
}

function views():Int {
	var bytes = Bytes.alloc(16);
	for (position in 0...bytes.length)
		bytes.set(position, 0xF0 + position);
	var view = bytes.view(2, 10);
	if (sumBytes(view) != 10 * 0xF0 + 65)
		return 21;
	if (view.getUInt16(0) != 0xF3F2 || view.getInt16(0) != 0xF3F2 - 0x10000 || view.getInt32(1) != 0xF6F5F4F3)
		return 22;
	bytes.setDouble(4, -1.5);
	bytes.setFloat(12, 0.25);
	bytes.setInt32(2, -7);
	if (view.getInt32(0) != -7 || view.length != 10)
		return 23;
	bytes.setDouble(3, 2.75);
	if (view.getFloat64(1) != 2.75)
		return 24;
	bytes.setFloat(8, -0.5);
	if (view.getFloat32(6) != -0.5)
		return 25;
	bytes.setInt32(2, 5);
	bytes.setInt32(6, 0);
	if (view.getInt64(0) != 5)
		return 26;
	if (!throws(() -> sumWords(view, view.length)) || reached != 7 || throws(() -> sumWords(view, 7)))
		return 27;
	if (!throws(() -> view.get(10)) || !throws(() -> view.get(-1)) || !throws(() -> view.getInt16(9))
		|| !throws(() -> view.getUInt16(-1)) || !throws(() -> view.getInt32(7)) || !throws(() -> view.getInt64(3))
		|| !throws(() -> view.getFloat32(7)) || !throws(() -> view.getFloat64(3))
		|| !throws(() -> view.getInt32(0x7FFFFFFF)))
		return 28;
	// A view shorter than what is read: its length less the size is negative.
	var short = bytes.view(0, 2);
	if (!throws(() -> short.getInt32(0)) || !throws(() -> short.getFloat64(-6)))
		return 29;
	return 0;
}

function arrays():Int {
	if (pairs([1, 2, 3, 4]) != 35 || pairs([]) != 0 || pairs([5]) != 0 || pairsTo([1, 2, 3], 3) != 8)
		return 41;
	if (!throws(() -> pairsTo([1, 2, 3], 4)) || reached != 2)
		return 42;
	return 0;
}

function main():Int {
	for (failed in [slices(), views(), arrays()])
		if (failed != 0)
			return failed;
	return 42;
}

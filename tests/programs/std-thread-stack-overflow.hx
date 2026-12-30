import runtime.ValueText;
import std.thread.Thread;
#if !wasm
import std.process.Environment;
import std.process.OperatingSystem;
#end

// A thread that catches a stack overflow survives the next one too once it calls Thread.recoverStackOverflow: Windows takes
// the stack's guard page away at the first, and without it the second ends the process (0xC0000005). Elsewhere an overflow
// is not an exception, so the program only checks that there is nothing to recover. An overflow that allocates in every
// frame may come inside the allocator; another thread must still allocate after it.

// Not a tail call nor an accumulation a compiler could turn into a loop.
function deep(n:Int):Int
	return n == 0 ? 0 : deep(n - 1) * 31 + n;

// Allocates in every frame, so the overflow can come inside the allocator: it must not leave the collector's lock held.
function deepAllocating(n:Int, kept:Array<Array<Int>>):Int {
	kept.push([n]);
	return n == 0 ? 0 : 1 + deepAllocating(n - 1, kept);
}

function overflows(allocating:Bool):Bool {
	try {
		if (allocating)
			deepAllocating(1 << 30, []);
		else
			deep(1 << 30);
		return false;
	} catch (error:Dynamic) {
		return ValueText.of(error).utf8Bytes().indexOf("Stack overflow") >= 0;
	}
}

function main():Int {
	if (Environment.operatingSystem() != OperatingSystem.Windows)
		return Thread.recoverStackOverflow() ? 1 : 42;
	return Thread.spawn("test.overflow", () -> {
		if (Thread.recoverStackOverflow())
			return 2;
		for (round in 0...3) {
			if (!overflows(false))
				return 3 + round;
			if (!Thread.recoverStackOverflow())
				return 6 + round;
		}
		for (round in 0...3) {
			if (!overflows(true))
				return 9 + round;
			Thread.recoverStackOverflow();
			// Another thread still allocates (and collects).
			var cells = Thread.spawn("test.allocate", () -> [for (i in 0...200000) [i]].length).join();
			if (cells != 200000)
				return 12 + round;
		}
		return 42;
	}).join();
}

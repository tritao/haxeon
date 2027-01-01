// The program tests/integration/test-aot-debug-locals.sh debugs with gdb as an optimized-debug build (ADR 0026): `-O2`, where
// the C compiler inlines `cover`, which the IR leaves to it as a call, and the locals and fields of its caller, `measure`,
// are still read by name. The inputs come from the environment, which keeps the optimizer from computing them.

import std.process.Environment;

class Box {
	public var width:Int;
	public var height:Int;

	public function new(width:Int, height:Int) {
		this.width = width;
		this.height = height;
	}
}

function cover(box:Box):Int {
	return box.width * box.height; // BP_INLINED
}

function measure(box:Box, rounds:Int):Int {
	var total = 0;
	for (round in 0...rounds) {
		var covered = cover(box);
		total = total + covered;
		// A call the C compiler cannot see through, after which it reads the fields again.
		trace(covered);
		box.width = box.width + 1;
	}
	return total;
}

function main():Void {
	var seed = Environment.variable("AOT_DEBUG_SEED") == null ? 5 : 6;
	var box = new Box(seed + 1, seed + 2);
	var total = measure(box, seed);
	trace(total);
}

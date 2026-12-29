// Fields a loop both reads and writes are carried in locals (`IrLoopFieldCarry`): the object still has each value that was
// stored when the loop traps, calls what writes the field, or writes it through another reference.
import haxe.io.Bytes;

class Cursor {
	public var at = 0;
	public var seed = 42;

	public function new() {}

	public function next():Int {
		seed = (seed * 3877 + 29573) % 139968;
		return seed;
	}

	public function fill(out:Bytes, count:Int):Void
		for (_ in 0...count)
			out.set(at++, next() % 256);

	public function skip():Void
		at += 10;

	public function skipping(count:Int):Int {
		var total = 0;
		for (i in 0...count) {
			at++;
			if (i % 3 == 0)
				skip();
			total += at;
		}
		return total;
	}

	public function both(other:Cursor, count:Int):Int {
		var total = 0;
		for (_ in 0...count) {
			at++;
			other.at += 2;
			total += at;
		}
		return total;
	}
}

function main():Int {
	var cursor = new Cursor(), out = Bytes.alloc(100);
	cursor.fill(out, 100);
	if (cursor.at != 100 || cursor.seed != 115574 || out.get(99) != 115574 % 256)
		return 1;
	var short = new Cursor();
	try {
		short.fill(Bytes.alloc(7), 100);
		return 2;
	} catch (_:haxe.Exception) {}
	// The eighth store is outside: the position and the seed had moved past it.
	if (short.at != 8 || short.seed == 42)
		return 3;
	var skipped = new Cursor();
	if (skipped.skipping(5) != 11 + 12 + 13 + 24 + 25 || skipped.at != 25)
		return 4;
	var same = new Cursor();
	if (same.both(same, 3) != 3 + 6 + 9 || same.at != 9)
		return 5;
	return 42;
}

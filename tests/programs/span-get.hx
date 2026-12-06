import runtime.memory.NativeArena;
import runtime.memory.RawPtr;
import runtime.memory.Span;

/** A span with fields of its own after the span's. */
class Counted extends Span<Int32> {
	public var reads = 0;

	public function new(base:RawPtr<Int32>, length:Int)
		super(base, length);

	public function read(index:Int):Int {
		reads++;
		return get(index);
	}

	/** The base's `get`, which is this span's: no subclass replaces it. */
	public function readBase(index:Int):Int
		return super.get(index);
}

/** Whether reading element `index` raises instead of reading. */
function raises(span:Span<Int32>, index:Int):Bool {
	try {
		span.get(index);
	} catch (_:Dynamic) {
		return true;
	}
	return false;
}

/** The first element of any span, read where its element type is a parameter. */
function first<T>(span:Span<T>):T
	return span.get(0);

function main():Int {
	var arena = new NativeArena(128);
	var ints:RawPtr<Int32> = arena.alloc(4);
	for (index in 0...4)
		ints.offset(index).store((index + 1) * 11);
	var span = new Span(ints, 4);
	if (span.get(0) != 11 || span.get(3) != 44)
		return 1;
	var sum = 0;
	for (index in 0...span.length)
		sum += span.get(index);
	if (sum != 110)
		return 2;
	// The length bounds the read, not the memory behind it.
	if (!raises(new Span(ints, 3), 3) || !raises(span, 4) || !raises(span, -1) || raises(new Span(ints, 3), 2))
		return 3;
	var bytes:RawPtr<Int8> = arena.alloc(4);
	bytes.offset(1).store(-2);
	var unsignedBytes:RawPtr<UInt8> = bytes.castTo();
	if (new Span(bytes, 4).get(1) != -2 || new Span(unsignedBytes, 4).get(1) != 254)
		return 4;
	var shorts:RawPtr<Int16> = arena.alloc(2);
	shorts.offset(1).store(-300);
	var unsignedShorts:RawPtr<UInt16> = shorts.castTo();
	if (new Span(shorts, 2).get(1) != -300 || new Span(unsignedShorts, 2).get(1) != 65236)
		return 5;
	var floats:RawPtr<Float> = arena.alloc(2);
	floats.offset(0).store(1.5);
	floats.offset(1).store(2.5);
	if (new Span(floats, 2).get(1) != 2.5)
		return 6;
	var longs:RawPtr<Int64> = arena.alloc(2);
	longs.offset(1).store(haxe.Int64.make(1, 2));
	if (new Span(longs, 2).get(1) != haxe.Int64.make(1, 2))
		return 7;
	var counted = new Counted(ints, 4);
	if (counted.read(2) != 33 || counted.reads != 1 || counted.get(1) != 22 || counted.readBase(3) != 44)
		return 8;
	if (first(span) != 11 || first(new Span(floats, 2)) != 1.5)
		return 9;
	return 42;
}

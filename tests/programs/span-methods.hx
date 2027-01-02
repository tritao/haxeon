import runtime.memory.NativeArena;
import runtime.memory.NativeSpan;
import runtime.memory.NativeSpanOwner;
import runtime.memory.RawPtr;
import runtime.memory.Span;
import std.text.Format;

/** A span with fields of its own after the span's. */
class Counted extends Span<Int32> {
	public var reads = 0;

	public unsafe function new(base:RawPtr<Int32>, length:Int)
		super(base, length, RawPtr.nullPtr());

	public function read(index:Int):Int {
		reads++;
		return get(index);
	}
}

/** An owner a test closes. */
class Owner extends NativeSpanOwner {
	public function new()
		super();
}

/** Whether `action` raises the out-of-bounds error every target raises for a span or an array. */
function outOfBounds(action:() -> Void):Bool {
	try {
		action();
	} catch (error:RuntimeError) {
		return error.kind == RuntimeErrorKind.IndexOutOfBounds;
	}
	return false;
}

/** Whether `action` raises the error a read through null raises. */
function nullAccess(action:() -> Void):Bool {
	try {
		action();
	} catch (error:RuntimeError) {
		return error.kind == RuntimeErrorKind.NullAccess;
	}
	return false;
}

/** Whether `action` raises the error a read of a closed native span raises. */
function closed(action:() -> Void):Bool {
	try {
		action();
	} catch (error:Exception) {
		return error.message == "Native span's owner is closed";
	}
	return false;
}

/** The last element of any span, read where its element type is a parameter. */
function last<T>(span:Span<T>):T
	return unsafe {
		span.slice(span.length - 1, 1).at(0).load()
	};

/** Spans of each element width, read, sliced and copied, and their out-of-bounds errors. */
function spans(arena:NativeArena):Int {
	var ints:RawPtr<Int32> = arena.alloc(4);
	unsafe {
		for (index in 0...4)
			ints.offset(index).store((index + 1) * 11);
	}
	var span = unsafe {
		new Span(ints, 4, RawPtr.nullPtr())
	};
	if (span.get(0) != 11 || span.get(3) != 44)
		return 1;
	var sum = 0;
	for (index in 0...span.length)
		sum += span.get(index);
	if (sum != 110)
		return 2;
	// The length bounds a read, not the memory behind it, and one unsigned check rejects a negative index.
	var shorter = unsafe {
		new Span(ints, 3, RawPtr.nullPtr())
	};
	if (!outOfBounds(() -> shorter.get(3)) || !outOfBounds(() -> span.get(4)) || !outOfBounds(() -> span.get(-1))
		|| shorter.get(2) != 33)
		return 3;
	if (unsafe {
		span.at(2).load()
	} != 33 || span.at(0) != ints || !outOfBounds(() -> span.at(4))
		|| !outOfBounds(() -> span.at(-1)))
		return 4;
	var middle = span.slice(1, 2);
	if (middle.length != 2 || middle.get(0) != 22 || middle.get(1) != 33 || !outOfBounds(() -> middle.get(2)))
		return 5;
	if (span.slice(4, 0).length != 0 || !outOfBounds(() -> span.slice(3, 2)) || !outOfBounds(() -> span.slice(-1, 1))
		|| !outOfBounds(() -> span.slice(0, -1)) || !outOfBounds(() -> span.slice(5, 0)))
		return 6;
	var copied = middle.toArray();
	if (copied.length != 2 || copied[0] != 22 || copied[1] != 33 || span.slice(0, 0).toArray().length != 0)
		return 7;
	unsafe {
		var bytes:RawPtr<Int8> = arena.alloc(4);
		bytes.offset(1).store(-2);
		var unsignedBytes:RawPtr<UInt8> = bytes.castTo();
		if (new Span(bytes, 4, RawPtr.nullPtr()).get(1) != -2
			|| new Span(unsignedBytes, 4, RawPtr.nullPtr()).get(1) != 254)
			return 8;
		var shorts:RawPtr<Int16> = arena.alloc(2);
		shorts.offset(1).store(-300);
		var unsignedShorts:RawPtr<UInt16> = shorts.castTo();
		if (new Span(shorts, 2, RawPtr.nullPtr()).get(1) != -300
			|| new Span(unsignedShorts, 2, RawPtr.nullPtr()).get(1) != 65236)
			return 9;
		var singles:RawPtr<Float32> = arena.alloc(2);
		singles.offset(1).store(1.25);
		if (new Span(singles, 2, RawPtr.nullPtr()).get(1) != 1.25)
			return 10;
		var floats:RawPtr<Float> = arena.alloc(2);
		floats.offset(0).store(1.5);
		floats.offset(1).store(2.5);
		var floatSpan = new Span(floats, 2, RawPtr.nullPtr());
		if (floatSpan.get(1) != 2.5 || floatSpan.toArray()[0] != 1.5 || last(floatSpan) != 2.5)
			return 11;
		var longs:RawPtr<Int64> = arena.alloc(2);
		longs.offset(1).store(std.Int64.make(1, 2));
		if (new Span(longs, 2, RawPtr.nullPtr()).get(1) != std.Int64.make(1, 2))
			return 12;
		// A pointer element is the target's width: 8 bytes on HashLink, 4 on Wasm.
		var pointers:RawPtr<RawPtr<Int32>> = arena.alloc(2);
		pointers.offset(1).store(ints.offset(3));
		var pointerSpan = new Span(pointers, 2, RawPtr.nullPtr());
		if (pointerSpan.get(1).load() != 44 || pointerSpan.toArray()[1] != ints.offset(3))
			return 15;
		var counted = new Counted(ints, 4);
		if (counted.read(2) != 33 || counted.reads != 1 || counted.at(3).load() != 44
			|| counted.slice(1, 1).get(0) != 22
			|| last(counted) != 44 || !outOfBounds(() -> counted.read(4)))
			return 13;
		var written = new Span(ints, 4, RawPtr.nullPtr());
		written.set(0, 5);
		written.slice(2, 2).set(1, -6);
		if (written.get(0) != 5 || ints.offset(3).load() != -6 || !outOfBounds(() -> written.set(4, 0))
			|| !outOfBounds(() -> written.set(-1, 0)) || !outOfBounds(() -> written.slice(0, 2).set(2, 0)))
			return 16;
		var floatsWritten = new Span(floats, 2, RawPtr.nullPtr());
		floatsWritten.set(1, 3.5);
		new Span(singles, 2, RawPtr.nullPtr()).set(0, 0.5);
		if (floatsWritten.get(1) != 3.5 || singles.offset(0).load() != 0.5)
			return 17;
	}
	var none:Null<Span<Int32>> = null;
	if (!nullAccess(() -> @:nullSafety(Off) none.get(0)))
		return 14;
	return 0;
}

/** The bytes `span` holds before `count`, as two hexadecimal digits each. */
function hex(span:Span<UInt8>, count:Int):String {
	var digits = "";
	for (index in 0...count)
		digits += Format.hex(span.get(index), 2).toUpperCase();
	return digits;
}

/** UTF-8 written into byte spans: each width of code point, exactly full, too short, and empty. */
function utf8(arena:NativeArena):Int {
	var buffer = unsafe {
		new Span<UInt8>(arena.alloc(16), 16, RawPtr.nullPtr())
	};
	var text = "a\u00E9\u20AC\u{1F600}";
	if (text.writeUtf8(buffer) != 10 || text.byteLength() != 10 || hex(buffer, 10) != "61C3A9E282ACF09F9880")
		return 30;
	var exact = buffer.slice(4, 4);
	if ("\u{1F600}".writeUtf8(exact) != 4 || hex(exact, 4) != "F09F9880")
		return 31;
	if ("\u00E9".writeUtf8(buffer, 14) != 2 || hex(buffer.slice(14, 2), 2) != "C3A9")
		return 32;
	if (!outOfBounds(() -> "\u{1F600}".writeUtf8(buffer.slice(0, 3))) || !outOfBounds(() -> "abc".writeUtf8(buffer, 14))
		|| !outOfBounds(() -> "a".writeUtf8(buffer, -1)) || !outOfBounds(() -> "".writeUtf8(buffer, 17)))
		return 33;
	if ("".writeUtf8(buffer.slice(0, 0)) != 0 || "".writeUtf8(buffer, 16) != 0)
		return 34;
	return 0;
}

/** Native spans, which are spans whose reads also check that their owner is open. */
function nativeSpans(arena:NativeArena):Int {
	var ints:RawPtr<Int32> = arena.alloc(4);
	unsafe {
		for (index in 0...4)
			ints.offset(index).store(index * 7);
	}
	var owner = new Owner(),
		native = unsafe {
			new NativeSpan<Int32>(ints, 4)
		}.ownedBy(owner);
	if (native.length() != 4 || native.get(3) != 21 || unsafe {
		native.at(1).load()
	} != 7
		|| unsafe {
		native.data()
	} != ints)
		return 20;
	if (!outOfBounds(() -> native.get(4)) || !outOfBounds(() -> native.at(-1))
		|| !outOfBounds(() -> native.slice(2, 3)))
		return 21;
	var part = native.slice(1, 2);
	if (part.length() != 2 || part.get(1) != 14 || part.toArray().join(",") != "7,14")
		return 22;
	var span:Span<Int32> = unsafe {
		native.asSpan()
	};
	if (span.length != 4 || span.get(2) != 14 || span.base != ints || !span.owner.isNull() || last(span) != 21)
		return 23;
	owner.dispose();
	if (native.isOpen() || part.isOpen() || !closed(() -> native.get(0)) || !closed(() -> part.at(0))
		|| !closed(() -> native.toArray()) || !closed(() -> native.slice(0, 1)))
		return 24;
	return 0;
}

function main():Int {
	var arena = new NativeArena(256);
	var failed = spans(arena);
	if (failed == 0)
		failed = nativeSpans(arena);
	if (failed == 0)
		failed = utf8(arena);
	arena.dispose();
	return failed == 0 ? 42 : failed;
}

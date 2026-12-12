package std.builtin;

import runtime.memory.Span;
import std.RuntimeError;
import std.RuntimeErrorKind;
import std.text.Storage;

/**
	The String methods that write into a span, receiver first (ADR 0020), apart from `std.builtin.StringMethods`: the scanner
	loads a built-in type's module where a source calls one of its methods, and every program calls a String method, so the
	span types come with this module only where a source writes a String into one.
**/
class StringSpanMethods {
	/**
		`text.writeUtf8(into, offset)`: writes the UTF-8 of `text` into `into` from `offset` (its start when omitted) and
		returns how many bytes it took, `text.byteLength()`, without allocating: for filling a buffer native code reads.
		When the bytes do not fit it raises an out-of-bounds error, and what it wrote before is unspecified.
	**/
	public static inline function writeUtf8(text:String, @:scoped into:Span<UInt8>, offset:Int = 0):Int
		return writeUtf8Into(text, into, offset);
}

#if wasm
/**
	Writes the UTF-8 of `text` into `into` from `offset` and returns how many bytes it took: its bytes as they are stored,
	with one bounds check before them.
**/
internal function writeUtf8Into(text:String, @:scoped into:Span<UInt8>, offset:Int):Int {
	var length = Storage.utf8Length(text);
	if (offset < 0 || offset > into.length || length > into.length - offset)
		utf8Overflow(offset, length, into.length);
	var out = into.base.offset(offset);
	for (index in 0...length)
		out.offset(index).store(cast Storage.byteAt(text, index));
	return length;
}
#else
/**
	Writes the UTF-8 of `text` into `into` from `offset` and returns how many bytes it took: each code point encoded from its
	UTF-16 units, checked against `into` before it is written. A surrogate without its pair takes the three bytes of itself.
**/
internal function writeUtf8Into(text:String, @:scoped into:Span<UInt8>, offset:Int):Int {
	var capacity = into.length;
	if (offset < 0 || offset > capacity)
		utf8Overflow(offset, 0, capacity);
	var out = into.base, written = offset, unit = 0, end = text.length;
	while (unit < end) {
		var code = Storage.codePointAt(text, unit);
		unit += code >= 0x10000 ? 2 : 1;
		var size = code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;
		if (size > capacity - written)
			utf8Overflow(offset, written - offset + size, capacity);
		var at = out.offset(written);
		if (size == 1)
			at.store(cast code);
		else {
			var shift = 6 * (size - 1);
			at.store(cast((size == 2 ? 0xC0 : size == 3 ? 0xE0 : 0xF0) | (code >> shift)));
			for (index in 1...size) {
				shift -= 6;
				at.offset(index).store(cast(0x80 | ((code >> shift) & 0x3F)));
			}
		}
		written += size;
	}
	return written - offset;
}
#end

/** Raises the out-of-bounds error of at least `bytes` bytes of UTF-8 written from `offset` into a span of `capacity`. */
@:noReturn
internal function utf8Overflow(offset:Int, bytes:Int, capacity:Int):Void
	throw new RuntimeError(RuntimeErrorKind.IndexOutOfBounds,
		'UTF-8 range $offset+$bytes is out of bounds for length $capacity');

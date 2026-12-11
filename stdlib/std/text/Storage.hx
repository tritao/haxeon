package std.text;

import runtime.memory.Span;
import std.RuntimeError;
import std.RuntimeErrorKind;

// Reading a String at its storage offsets, which are what a `TextIndex` holds (ADR 0012): bytes of UTF-8 on Wasm, which
// stores strings as UTF-8, and UTF-16 units on HashLink until it does too, when only this module changes. Every offset given
// is at a code point boundary, as `isBoundary` checks. A byte that starts no UTF-8 sequence, or a surrogate without its pair,
// stands for itself.
#if wasm
@:hlNative("haxeon_runtime", "__string_byte_at")
internal extern function byteAt(text:String, offset:Int):Int;

@:hlNative("haxeon_runtime", "__string_byte_slice")
internal extern function byteSlice(text:String, start:Int, end:Int):String;

@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function utf8Length(text:String):Int;

/** The storage offset where `text` ends. */
internal inline function end(text:String):Int
	return utf8Length(text);

/** The code point that starts at `offset`, which is before the end of `text`. */
internal function codePointAt(text:String, offset:Int):Int {
	var lead = byteAt(text, offset), width = sequenceWidth(lead);
	if (width == 1 || offset + width > end(text))
		return lead;
	var code = lead & (0xFF >> (width + 1));
	for (at in offset + 1...offset + width)
		code = (code << 6) | (byteAt(text, at) & 0x3F);
	return code;
}

/** The offset after the code point that starts at `offset`. */
internal function next(text:String, offset:Int):Int {
	var width = sequenceWidth(byteAt(text, offset));
	return offset + width > end(text) ? offset + 1 : offset + width;
}

/** How much storage the code point `code` takes, as `codePointAt` read it: its UTF-8 bytes. */
internal inline function width(code:Int):Int
	return code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;

/** Whether `text` is ASCII: at once, as a string's count of UTF-16 units is its byte count exactly when it is. */
internal inline function isAscii(text:String):Bool
	return utf8Length(text) == text.length;

/** The offset of the code point that ends at `offset`, which is after the start of `text`. */
internal function previous(text:String, offset:Int):Int {
	var at = offset - 1;
	while (at > 0 && offset - at < 4 && isContinuation(byteAt(text, at)))
		at--;
	return at;
}

/** Whether `offset` is in `text` and not inside a code point. */
internal function isBoundary(text:String, offset:Int):Bool
	return offset >= 0 && offset <= end(text) && (offset == end(text) || !isContinuation(byteAt(text, offset)));

/** The text from `start` to `end`. */
internal function slice(text:String, start:Int, end:Int):String
	return byteSlice(text, start, end);

/** Where `needle` first starts at `from` or after it; -1 when it does not. */
internal function find(text:String, needle:String, from:Int):Int {
	var length = end(needle), last = end(text) - length;
	var at = from;
	while (at <= last) {
		if (matchesAt(text, needle, at, length))
			return at;
		at++;
	}
	return -1;
}

/** Where the last `needle` that ends at `before` or earlier starts; -1 when there is none. */
internal function findLast(text:String, needle:String, before:Int):Int {
	var length = end(needle), at = before - length;
	while (at >= 0) {
		if (matchesAt(text, needle, at, length))
			return at;
		at--;
	}
	return -1;
}

/** How many bytes `text` takes as UTF-8. */
internal inline function byteLength(text:String):Int
	return utf8Length(text);

internal function matchesAt(text:String, needle:String, at:Int, length:Int):Bool {
	for (index in 0...length)
		if (byteAt(text, at + index) != byteAt(needle, index))
			return false;
	return true;
}

/** How many bytes the sequence that `lead` starts takes; 1 for a byte that starts none. */
internal function sequenceWidth(lead:Int):Int
	return lead < 0xC0 ? 1 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : lead < 0xF8 ? 4 : 1;

internal function isContinuation(byte:Int):Bool
	return byte & 0xC0 == 0x80;
/**
	The storage offset `units` UTF-16 units into `text`, counting on from `fromUnits` units at `fromOffset`, an earlier
	pair: the Haxe API counts in units, and counting on from the last pair keeps a scan forward linear.
**/
internal function offsetOfUnits(text:String, units:Int, fromUnits:Int, fromOffset:Int):Int {
	var count = fromUnits, offset = fromOffset, end = end(text);
	while (count < units && offset < end) {
		count += codePointAt(text, offset) >= 0x10000 ? 2 : 1;
		offset = next(text, offset);
	}
	return offset;
}

/** How many UTF-16 units come before the storage offset `offset` in `text`, counting on from an earlier pair. */
internal function unitsOfOffset(text:String, offset:Int, fromUnits:Int, fromOffset:Int):Int {
	var count = fromUnits, at = fromOffset;
	while (at < offset) {
		count += codePointAt(text, at) >= 0x10000 ? 2 : 1;
		at = next(text, at);
	}
	return count;
}

/**
	Writes the UTF-8 of `text` into `into` from `offset` and returns how many bytes it took: its bytes as they are stored,
	with one bounds check before them.
**/
internal function writeUtf8(text:String, @:scoped into:Span<UInt8>, offset:Int):Int {
	var length = utf8Length(text);
	if (offset < 0 || offset > into.length || length > into.length - offset)
		utf8Overflow(offset, length, into.length);
	var out = into.base.offset(offset);
	for (index in 0...length)
		out.offset(index).store(cast byteAt(text, index));
	return length;
}
#else
@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function utf8Length(text:String):Int;

/** The storage offset where `text` ends. */
internal inline function end(text:String):Int
	return text.length;

/** The code point that starts at `offset`, which is before the end of `text`. */
internal inline function codePointAt(text:String, offset:Int):Int {
	var code:Int = text.charCodeAt(offset) ?? 0;
	if (isHighSurrogate(code) && offset + 1 < text.length) {
		var low:Int = text.charCodeAt(offset + 1) ?? 0;
		if (isLowSurrogate(low))
			return 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
	}
	return code;
}

/** The offset after the code point that starts at `offset`. */
internal inline function next(text:String, offset:Int):Int
	return offset + (codePointAt(text, offset) >= 0x10000 ? 2 : 1);

/** How much storage the code point `code` takes, as `codePointAt` read it: its UTF-16 units. */
internal inline function width(code:Int):Int
	return code >= 0x10000 ? 2 : 1;

/** Whether `text` is ASCII: each of its units below 0x80. */
internal function isAscii(text:String):Bool {
	for (index in 0...text.length)
		if ((text.charCodeAt(index) ?? 0) >= 0x80)
			return false;
	return true;
}

/** The offset of the code point that ends at `offset`, which is after the start of `text`. */
internal function previous(text:String, offset:Int):Int
	return offset >= 2 && isLowSurrogate(text.charCodeAt(offset - 1) ?? 0)
		&& isHighSurrogate(text.charCodeAt(offset - 2) ?? 0) ? offset - 2 : offset - 1;

/** Whether `offset` is in `text` and not inside a code point. */
internal function isBoundary(text:String, offset:Int):Bool
	return offset >= 0 && offset <= text.length && (offset == 0 || offset == text.length
		|| !(isLowSurrogate(text.charCodeAt(offset) ?? 0) && isHighSurrogate(text.charCodeAt(offset - 1) ?? 0)));

/** The text from `start` to `end`. */
internal function slice(text:String, start:Int, end:Int):String
	return text.substring(start, end);

/** Where `needle` first starts at `from` or after it; -1 when it does not. */
internal function find(text:String, needle:String, from:Int):Int
	return text.indexOf(needle, from);

/** Whether `needle`, `length` units long, is in `text` at `at`. */
internal function matchesAt(text:String, needle:String, at:Int, length:Int):Bool {
	for (index in 0...length)
		if (text.charCodeAt(at + index) != needle.charCodeAt(index))
			return false;
	return true;
}

/** Where the last `needle` that ends at `before` or earlier starts; -1 when there is none. */
internal function findLast(text:String, needle:String, before:Int):Int {
	var limit = before - needle.length;
	return limit < 0 ? -1 : text.lastIndexOf(needle, limit);
}

/** How many bytes `text` takes as UTF-8. */
internal inline function byteLength(text:String):Int
	return utf8Length(text);

internal function isHighSurrogate(code:Int):Bool
	return code >= 0xD800 && code <= 0xDBFF;

internal function isLowSurrogate(code:Int):Bool
	return code >= 0xDC00 && code <= 0xDFFF;
/** The storage offset `units` UTF-16 units into `text`: the units themselves on HashLink. */
internal inline function offsetOfUnits(text:String, units:Int, fromUnits:Int, fromOffset:Int):Int
	return units;

/** How many UTF-16 units come before the storage offset `offset` in `text`: the offset itself on HashLink. */
internal inline function unitsOfOffset(text:String, offset:Int, fromUnits:Int, fromOffset:Int):Int
	return offset;

/**
	Writes the UTF-8 of `text` into `into` from `offset` and returns how many bytes it took: each code point encoded from its
	UTF-16 units, checked against `into` before it is written. A surrogate without its pair takes the three bytes of itself.
**/
internal function writeUtf8(text:String, @:scoped into:Span<UInt8>, offset:Int):Int {
	var capacity = into.length;
	if (offset < 0 || offset > capacity)
		utf8Overflow(offset, 0, capacity);
	var out = into.base, written = offset, unit = 0, end = text.length;
	while (unit < end) {
		var code = codePointAt(text, unit);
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

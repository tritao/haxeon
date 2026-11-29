package std.bytes;

import std.bytes.Encoding;

@:hlNative("haxeon_runtime", "__bytes_sub")
internal extern function copyRange(bytes:Bytes, pos:Int, len:Int):Bytes;

@:hlNative("haxeon_runtime", "__bytes_get_string")
internal extern function decodeRange(bytes:Bytes, pos:Int, len:Int):String;

// The runtime's reads, which every backend inlines. Outside the bytes `byteAt` answers -1, which no byte is, so `get` checks
// only its answer; the others answer 0 there, and their readers check the range first.
@:hlNative("haxeon_runtime", "__bytes_get")
internal extern function byteAt(bytes:Bytes, pos:Int):Int;

@:hlNative("haxeon_runtime", "__bytes_get_i32")
internal extern function int32At(bytes:Bytes, pos:Int):Int;

@:hlNative("haxeon_runtime", "__bytes_get_float")
internal extern function floatAt(bytes:Bytes, pos:Int):Float;

@:hlNative("haxeon_runtime", "__bytes_get_double")
internal extern function doubleAt(bytes:Bytes, pos:Int):Float;

// The Bytes methods that check a range, written in Haxe once for every target: the reads (`get`, `getInt32`, `getFloat`,
// `getDouble`), `sub`, `getString`, and the throw of the writers the runtime checks. The compiler maps each method to its
// function here (`PlatformAbi`) and loads this module with `std.bytes.Bytes`, as almost every use of Bytes calls one.

/** The byte at `pos`; outside the bytes, throws. */
inline function get(bytes:Bytes, pos:Int):Int {
	var value = byteAt(bytes, pos);
	if (value < 0)
		outsideBounds();
	return value;
}

/** The 32-bit integer at `pos`, little-endian; outside the bytes, throws. */
inline function getInt32(bytes:Bytes, pos:Int):Int {
	if (pos < 0 || pos > bytes.length - 4)
		outsideBounds();
	return int32At(bytes, pos);
}

/** The 32-bit float at `pos`, little-endian; outside the bytes, throws. */
inline function getFloat(bytes:Bytes, pos:Int):Float {
	if (pos < 0 || pos > bytes.length - 4)
		outsideBounds();
	return floatAt(bytes, pos);
}

/** The 64-bit float at `pos`, little-endian; outside the bytes, throws. */
inline function getDouble(bytes:Bytes, pos:Int):Float {
	if (pos < 0 || pos > bytes.length - 8)
		outsideBounds();
	return doubleAt(bytes, pos);
}
/** A copy of the `len` bytes at `pos`; outside the bytes, throws. */
function sub(bytes:Bytes, pos:Int, len:Int):Bytes {
	// `len > length - pos` rather than `pos + len > length`, which overflows for a large len.
	if (pos < 0 || len < 0 || len > bytes.length - pos)
		outsideBounds();
	return copyRange(bytes, pos, len);
}

/**
 * The string `len` bytes at `pos` encode in `encoding`: UTF-8 by default, or UTF-16 code units, little-endian, up to the
 * first zero unit (an odd last byte is a unit's low byte).
 */
function getString(bytes:Bytes, pos:Int, len:Int, encoding:Encoding = Utf8):String {
	if (pos < 0 || len < 0 || len > bytes.length - pos)
		outsideBounds();
	if (encoding == Utf8)
		return decodeRange(bytes, pos, len);
	// Transcoded to UTF-8, which every target decodes the same way; a unit takes at most three bytes, a pair four.
	var utf8 = Bytes.alloc(((len + 1) >> 1) * 3), size = 0, index = 0;
	while (index < len) {
		var code = codeUnit(bytes, pos, len, index);
		if (code == 0)
			break;
		index += 2;
		var low = index < len ? codeUnit(bytes, pos, len, index) : 0;
		if (code >= 0xD800 && code < 0xDC00 && low >= 0xDC00 && low < 0xE000) {
			code = ((code - 0xD800) << 10) + (low - 0xDC00) + 0x10000;
			index += 2;
		}
		if (code < 0x80)
			utf8.set(size++, code);
		else if (code < 0x800) {
			utf8.set(size++, 0xC0 | (code >> 6));
			utf8.set(size++, 0x80 | (code & 0x3F));
		} else if (code < 0x10000) {
			utf8.set(size++, 0xE0 | (code >> 12));
			utf8.set(size++, 0x80 | ((code >> 6) & 0x3F));
			utf8.set(size++, 0x80 | (code & 0x3F));
		} else {
			utf8.set(size++, 0xF0 | (code >> 18));
			utf8.set(size++, 0x80 | ((code >> 12) & 0x3F));
			utf8.set(size++, 0x80 | ((code >> 6) & 0x3F));
			utf8.set(size++, 0x80 | (code & 0x3F));
		}
	}
	return decodeRange(utf8, 0, size);
}

internal function codeUnit(bytes:Bytes, pos:Int, len:Int, index:Int):Int
	return bytes.get(pos + index) | (index + 1 < len ? bytes.get(pos + index + 1) << 8 : 0);

/**
 * What a method throws for a position or range outside the bytes, a misuse: the writers the runtime checks (`set`,
 * `setInt32`, `setFloat`, `setDouble`, `blit`), the reads and the other methods here.
 */
function outsideBounds():Void
	throw new Exception("std.bytes.Bytes: the position or range is outside the bytes");

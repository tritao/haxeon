package std.bytes;

#if wasm
import runtime.FloatBits;
#end
import std.bytes.Encoding;

#if !wasm
@:hlNative("haxeon_runtime", "__bytes_sub")
internal extern function copyRange(bytes:Bytes, pos:Int, len:Int):Bytes;

@:hlNative("haxeon_runtime", "__bytes_get_string")
internal extern function decodeRange(bytes:Bytes, pos:Int, len:Int):String;
#end

// The reads call the runtime's (`__bytes_get` and the rest, compiler intrinsics every backend inlines). Outside the bytes
// `__bytes_get` answers -1, which no byte is, so `get` checks only its answer; on non-Wasm targets the wider readers answer
// 0 there and check the range first; on Wasm they assemble from `__bytes_get`/`__bytes_try_set` and `FloatBits` so neither
// Wasm backend has to hand-emit duplicate multi-byte, compare, sub or getString loops.
// The compiler maps each method to its function here (`PlatformAbi`) and loads this module with `std.bytes.Bytes`, as almost
// every use of Bytes calls one.

/** The byte at `pos`; outside the bytes, throws. */
@:noGc inline function get(bytes:Bytes, pos:Int):Int {
	var value = __bytes_get(bytes, pos);
	if (value < 0)
		outsideBounds();
	return value;
}

#if wasm
/** The 32-bit integer at `pos`, little-endian; outside the bytes, throws. */
@:noGc function getInt32(bytes:Bytes, pos:Int):Int {
	if (pos < 0 || pos > bytes.length - 4)
		outsideBounds();
	return __bytes_get(bytes, pos)
		| (__bytes_get(bytes, pos + 1) << 8)
		| (__bytes_get(bytes, pos + 2) << 16)
		| (__bytes_get(bytes, pos + 3) << 24);
}

/** The 32-bit float at `pos`, little-endian; outside the bytes, throws. */
@:noGc function getFloat(bytes:Bytes, pos:Int):Float
	return FloatBits.fromInt32(getInt32(bytes, pos));

/** The 64-bit float at `pos`, little-endian; outside the bytes, throws. */
@:noGc function getDouble(bytes:Bytes, pos:Int):Float {
	if (pos < 0 || pos > bytes.length - 8)
		outsideBounds();
	var low = __bytes_get(bytes, pos)
		| (__bytes_get(bytes, pos + 1) << 8)
		| (__bytes_get(bytes, pos + 2) << 16)
		| (__bytes_get(bytes, pos + 3) << 24);
	var high = __bytes_get(bytes, pos + 4)
		| (__bytes_get(bytes, pos + 5) << 8)
		| (__bytes_get(bytes, pos + 6) << 16)
		| (__bytes_get(bytes, pos + 7) << 24);
	return FloatBits.fromInt64(Int64.fromHalves(high, low));
}

/** Writes the 32-bit integer `value` at `pos`, little-endian; outside the bytes, throws. */
@:noGc function setInt32(bytes:Bytes, pos:Int, value:Int):Void {
	if (pos < 0 || pos > bytes.length - 4)
		outsideBounds();
	_ = __bytes_try_set(bytes, pos, value);
	_ = __bytes_try_set(bytes, pos + 1, value >>> 8);
	_ = __bytes_try_set(bytes, pos + 2, value >>> 16);
	_ = __bytes_try_set(bytes, pos + 3, value >>> 24);
}

/** Writes the 32-bit float `value` at `pos`, little-endian; outside the bytes, throws. */
@:noGc function setFloat(bytes:Bytes, pos:Int, value:Float):Void
	setInt32(bytes, pos, FloatBits.toInt32(value));

/** Writes the 64-bit float `value` at `pos`, little-endian; outside the bytes, throws. */
@:noGc function setDouble(bytes:Bytes, pos:Int, value:Float):Void {
	if (pos < 0 || pos > bytes.length - 8)
		outsideBounds();
	var bits = FloatBits.toInt64(value);
	var low = bits.low;
	var high = bits.high;
	_ = __bytes_try_set(bytes, pos, low);
	_ = __bytes_try_set(bytes, pos + 1, low >>> 8);
	_ = __bytes_try_set(bytes, pos + 2, low >>> 16);
	_ = __bytes_try_set(bytes, pos + 3, low >>> 24);
	_ = __bytes_try_set(bytes, pos + 4, high);
	_ = __bytes_try_set(bytes, pos + 5, high >>> 8);
	_ = __bytes_try_set(bytes, pos + 6, high >>> 16);
	_ = __bytes_try_set(bytes, pos + 7, high >>> 24);
}

/** Compares `left` and `right` lexicographically as unsigned bytes. */
@:noGc function compare(left:Bytes, right:Bytes):Int {
	var leftLen = left.length;
	var rightLen = right.length;
	var len = leftLen < rightLen ? leftLen : rightLen;
	for (index in 0...len) {
		var a = __bytes_get(left, index);
		var b = __bytes_get(right, index);
		if (a != b)
			return a < b ? -1 : 1;
	}
	return leftLen < rightLen ? -1 : leftLen > rightLen ? 1 : 0;
}
#else
/** The 32-bit integer at `pos`, little-endian; outside the bytes, throws. */
@:noGc inline function getInt32(bytes:Bytes, pos:Int):Int {
	if (pos < 0 || pos > bytes.length - 4)
		outsideBounds();
	return __bytes_get_i32(bytes, pos);
}

/** The 32-bit float at `pos`, little-endian; outside the bytes, throws. */
@:noGc inline function getFloat(bytes:Bytes, pos:Int):Float {
	if (pos < 0 || pos > bytes.length - 4)
		outsideBounds();
	return __bytes_get_float(bytes, pos);
}

/** The 64-bit float at `pos`, little-endian; outside the bytes, throws. */
@:noGc inline function getDouble(bytes:Bytes, pos:Int):Float {
	if (pos < 0 || pos > bytes.length - 8)
		outsideBounds();
	return __bytes_get_double(bytes, pos);
}

/** Writes the 32-bit integer `value` at `pos`, little-endian; outside the bytes, throws. */
@:noGc inline function setInt32(bytes:Bytes, pos:Int, value:Int):Void {
	if (!__bytes_try_set_i32(bytes, pos, value))
		outsideBounds();
}

/** Writes the 32-bit float `value` at `pos`, little-endian; outside the bytes, throws. */
@:noGc inline function setFloat(bytes:Bytes, pos:Int, value:Float):Void {
	if (!__bytes_try_set_float(bytes, pos, value))
		outsideBounds();
}

/** Writes the 64-bit float `value` at `pos`, little-endian; outside the bytes, throws. */
@:noGc inline function setDouble(bytes:Bytes, pos:Int, value:Float):Void {
	if (!__bytes_try_set_double(bytes, pos, value))
		outsideBounds();
}

/** Compares `left` and `right` lexicographically as unsigned bytes. */
@:noGc inline function compare(left:Bytes, right:Bytes):Int
	return __bytes_compare(left, right);
#end

/** A copy of the `len` bytes at `pos`; outside the bytes, throws. */
function sub(bytes:Bytes, pos:Int, len:Int):Bytes {
	// `len > length - pos` rather than `pos + len > length`, which overflows for a large len.
	if (pos < 0 || len < 0 || len > bytes.length - pos)
		outsideBounds();
	#if wasm
	var out = Bytes.alloc(len);
	if (len > 0)
		out.blit(0, bytes, pos, len);
	return out;
	#else
	return copyRange(bytes, pos, len);
	#end
}

/**
 * The string `len` bytes at `pos` encode in `encoding`: UTF-8 by default, or UTF-16 code units, little-endian, up to the
 * first zero unit (an odd last byte is a unit's low byte).
 */
#if wasm
inline #end function getString(bytes:Bytes, pos:Int, len:Int, encoding:Encoding = Utf8):String {
	if (pos < 0 || len < 0 || len > bytes.length - pos)
		outsideBounds();
	return switch encoding {
		case Utf8:
			#if wasm
			Bytes.view(bytes, pos, len).toString();
			#else
			decodeRange(bytes, pos, len);
			#end
		case Utf16:
			getStringUtf16(bytes, pos, len);
	};
}

function getStringUtf16(bytes:Bytes, pos:Int, len:Int):String {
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
	#if wasm
	return Bytes.view(utf8, 0, size).toString();
	#else
	return decodeRange(utf8, 0, size);
	#end
}

internal function codeUnit(bytes:Bytes, pos:Int, len:Int, index:Int):Int
	return bytes.get(pos + index) | (index + 1 < len ? bytes.get(pos + index + 1) << 8 : 0);

/**
 * What a method throws for a position or range outside the bytes, a misuse: the writers the runtime checks (`set`,
 * `blit`), the reads and the other methods here.
 */
@:noReturn @:noGc function outsideBounds():Void
	throw Exception("the position or range is outside the bytes");

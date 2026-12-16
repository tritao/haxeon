package std.bytes;

import std.bytes.Encoding;

@:hlNative("haxeon_runtime", "__bytes_of_string")
internal extern function utf8Bytes(value:String):Bytes;

/** The bytes of `text` in `encoding`: UTF-8 by default, or UTF-16 code units, little-endian. */
function ofString(text:String, encoding:Encoding = Utf8):Bytes {
	if (encoding == Utf8)
		return utf8Bytes(text);
	var count = 0;
	for (_ in text.utf16Units())
		count++;
	var bytes = Bytes.alloc(count << 1);
	var index = 0;
	for (unit in text.utf16Units()) {
		bytes.set(index, unit);
		bytes.set(index + 1, unit >> 8);
		index += 2;
	}
	return bytes;
}

/** The bytes a string of hexadecimal digits spells, two digits a byte, in either case; throws for any other text. */
function ofHex(text:String):Bytes {
	// Hexadecimal is ASCII, so a byte of any other character is no digit.
	var source = text.utf8Bytes();
	if ((source.length & 1) != 0)
		throw new Exception('the hexadecimal "$text" has an odd number of digits');
	var bytes = Bytes.alloc(source.length >> 1);
	for (index in 0...bytes.length)
		bytes.set(index, (digit(source.get(index * 2), text) << 4) | digit(source.get(index * 2 + 1), text));
	return bytes;
}

internal function digit(code:Int, text:String):Int {
	if (code >= "0".code && code <= "9".code)
		return code - "0".code;
	if (code >= "a".code && code <= "f".code)
		return code - "a".code + 10;
	if (code >= "A".code && code <= "F".code)
		return code - "A".code + 10;
	throw new Exception('"$text" is not hexadecimal');
}

/**
 * A fixed-length sequence of bytes, read and written in place: `get`/`set` a byte, `getInt32`, `getUInt16`, `getInt64`,
 * `getFloat`, `getDouble` and their setters (little-endian), `blit`, `fill`, `sub`, `compare`, `getString` and `toHex`.
 * `getStruct<T>(pos)` and `setStruct<T>(pos, value)` read and write a flat struct `T` at `pos`, each field at its offset
 * in the struct's layout, after checking the struct's whole range; `Bytes.sizeOf<T>()` and `Bytes.alignOf<T>()` are that
 * layout's size (padding included, a multiple of the alignment) and alignment (its widest field's). A flat struct is one
 * whose fields are all numbers, Bools, abstracts of them or flat structs; any other `T` is a compile error.
 * A read or a write outside the bytes is a misuse, and throws, as `sub` and `getString` do.
 * `alloc`, `ofString` and `ofHex` make one.
 */
extern class Bytes {
	/** `length` new bytes, all zero. */
	@:hlNative("haxeon_runtime", "__bytes_alloc")
	public static function alloc(length:Int):Bytes;

	/** A view of `length` bytes of `bytes` from `offset`, which shares them rather than copying. */
	@:hlNative("haxeon_runtime", "__bytes_view")
	public static function view(bytes:Bytes, offset:Int, length:Int):Bytes;
}

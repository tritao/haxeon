package std.bytes;

import std.bytes.Encoding;

@:hlNative("haxeon_runtime", "__bytes_of_string")
internal extern function utf8Bytes(value:String):Bytes;

/** The bytes of `text` in `encoding`: UTF-8 by default, or UTF-16 code units, little-endian. */
inline function ofString(text:String, encoding:Encoding = Utf8):Bytes
	return switch encoding {
		case Utf8: ofUtf8String(text);
		case Utf16: ofStringUtf16(text);
	};

function ofUtf8String(text:String):Bytes
	return utf8Bytes(text);

function ofStringUtf16(text:String):Bytes {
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

#if wasm
/** The UTF-8 of `text`, to read and never to write: elsewhere it is the string's own bytes, on Wasm a copy. */
inline function overString(text:String):Bytes
	return ofString(text);
#else
/**
 * The UTF-8 of `text` where the string holds it, without a copy: to read and never to write, as a write would change the text
 * under everything that holds it. `text.utf8Bytes()` reads single bytes without an object; this is for what takes `Bytes`.
 */
@:hlNative("haxeon_runtime", "__bytes_over_string")
extern function overString(text:String):Bytes;
#end

/** Writes `text` in UTF-8 to `bytes` from `pos`, where there must be room for its `byteLength()` bytes. */
@:hlNative("haxeon_runtime", "__bytes_set_utf8")
extern function setString(bytes:Bytes, pos:Int, text:String):Void;

/** The bytes a string of hexadecimal digits spells, two digits a byte, in either case; throws for any other text. */
function ofHex(text:String):Bytes {
	// Hexadecimal is ASCII, so a byte of any other character is no digit.
	var source = text.utf8Bytes();
	if ((source.length & 1) != 0)
		throw Exception('the hexadecimal "$text" has an odd number of digits');
	var bytes = Bytes.alloc(source.length >> 1);
	for (index in 0...bytes.length)
		bytes.set(index, (digit(source.get(index * 2), text) << 4) | digit(source.get(index * 2 + 1), text));
	return bytes;
}

/**
 * The elements of `values` as bytes, without a copy: the memory the array holds them in, each struct laid out as
 * `getStruct<T>` reads it, `Bytes.sizeOf<T>()` bytes after the one before. It is what a vertex, instance or uniform buffer
 * upload takes, or a C function that reads an array of the struct.
 *
 * The view and the array share the memory, so a write to either is seen through both, until the array grows: its elements
 * then lie elsewhere, and the view keeps the memory it has. Make the view where it is used rather than keeping one. An array
 * that shrinks leaves zeros where the removed elements were. The view keeps its memory alive by itself,
 * so it is no `@:borrowedView`: one that is kept is stale at worst, and never of memory that is gone.
 *
 * `T` is a struct whose fields are all numbers, Bools or structs of them: any other struct, one that holds a String or an
 * object among them, is a compile error. An array of numbers throws. Only HashLink has the view; `ofStructs` copies, on every
 * target.
 */
@:only(hl)
function viewStructs<T:Portable>(values:Array<T>):Bytes
	return structBytes(cast values, Bytes.sizeOf<T>());

#if !wasm
@:hlNative("haxeon_runtime", "__value_array_bytes")
internal extern function structBytes(values:Array<Dynamic>, stride:Int):Bytes;
#end

/** A copy of the elements of `values` as bytes, laid out as `viewStructs` gives them: the view for every target. */
function ofStructs<T:Portable>(values:Array<T>):Bytes {
	final stride = Bytes.sizeOf<T>(), bytes = Bytes.alloc(values.length * stride);
	for (index in 0...values.length)
		bytes.setStruct<T>(index * stride, values[index]);
	return bytes;
}

internal function digit(code:Int, text:String):Int {
	if (code >= "0".code && code <= "9".code)
		return code - "0".code;
	if (code >= "a".code && code <= "f".code)
		return code - "a".code + 10;
	if (code >= "A".code && code <= "F".code)
		return code - "A".code + 10;
	throw Exception('"$text" is not hexadecimal');
}

/**
 * A fixed-length sequence of bytes, read and written in place: `get`/`set` a byte, `getInt32`, `getUInt16`, `getInt64`,
 * `getFloat`, `getDouble` and their setters (little-endian), `blit`, `fill`, `sub`, `compare`, `getString` and `toHex`.
 * `getStruct<T>(pos)` and `setStruct<T>(pos, value)` read and write a flat struct `T` at `pos`, each field at its offset
 * in the struct's layout, after checking the struct's whole range; `Bytes.sizeOf<T>()` and `Bytes.alignOf<T>()` are that
 * layout's size (padding included, a multiple of the alignment) and alignment (its widest field's). A flat struct is one
 * whose fields are all numbers, Bools, abstracts of them or flat structs; any other `T` is a compile error.
 * A read or a write outside the bytes is a misuse, and throws, as `sub` and `getString` do.
 * `bytes.view(offset, length)` is a `BytesView` of a part, to read in place without a copy or an object; the static
 * `Bytes.view` makes `Bytes` that share the memory, for what must keep them.
 * `alloc`, `ofString`, `ofHex` and `ofStructs` make one, and `viewStructs` views the memory of an array of structs.
 */
extern class Bytes {
	/** `length` new bytes, all zero. */
	@:hlNative("haxeon_runtime", "__bytes_alloc")
	public static function alloc(length:Int):Bytes;

	/**
	 * `Bytes` over `length` bytes of `bytes` from `offset`, which shares them rather than copying: an object, which may be kept and
	 * written. `bytes.view(offset, length)` is the `BytesView` to read a part where it lies.
	 */
	@:hlNative("haxeon_runtime", "__bytes_view")
	public static function view(bytes:Bytes, offset:Int, length:Int):Bytes;
}

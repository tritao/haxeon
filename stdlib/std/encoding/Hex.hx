package std.encoding;

import std.bytes.Bytes;

/*
 * Bytes as hexadecimal text (RFC 4648 section 8), called as `Hex.encode(bytes)`, `Hex.encodeUpper(bytes)` or
 * `Hex.decode(text)` after `import std.encoding.Hex;`. Each byte is two hexadecimal digits, most-significant nibble first.
 */

/** `bytes` as lowercase hexadecimal text (`0`-`9`, `a`-`f`), two characters per byte. */
function encode(bytes:Bytes):String
	return encodeWith(bytes, "a".code);

/** `bytes` as uppercase hexadecimal text (`0`-`9`, `A`-`F`), two characters per byte. */
function encodeUpper(bytes:Bytes):String
	return encodeWith(bytes, "A".code);

/**
 * The bytes that `text` spells in hexadecimal, in either case (`0`-`9`, `a`-`f`, `A`-`F`). Any non-hexadecimal
 * character is `Invalid` at its position, and an odd number of valid digits is `Truncated`.
 */
function decode(text:String):Result<Bytes, DecodeError> {
	// Read from the text's UTF-8 bytes. Every byte before one that fails is an ASCII hex digit, so its offset is a code point.
	var source = text.utf8Bytes(), length = source.length;
	var pairs = length >> 1;
	var output = Bytes.alloc(pairs);
	for (index in 0...pairs) {
		var offset = index << 1;
		var hi = digitOf(source.get(offset));
		if (hi < 0)
			return Err(Invalid(source.textIndex(offset)));
		var lo = digitOf(source.get(offset + 1));
		if (lo < 0)
			return Err(Invalid(source.textIndex(offset + 1)));
		output.set(index, (hi << 4) | lo);
	}
	if ((length & 1) != 0) {
		var last = length - 1;
		return digitOf(source.get(last)) < 0 ? Err(Invalid(source.textIndex(last))) : Err(Truncated);
	}
	return Ok(output);
}

internal function encodeWith(bytes:Bytes, letterBase:Int):String {
	var length = bytes.length;
	if (length == 0)
		return "";
	var output = Bytes.alloc(length << 1);
	for (index in 0...length) {
		var byte = bytes.get(index);
		var hi = byte >> 4;
		var lo = byte & 0x0F;
		output.set(index << 1, hi < 10 ? "0".code + hi : letterBase + hi - 10);
		output.set((index << 1) + 1, lo < 10 ? "0".code + lo : letterBase + lo - 10);
	}
	return output.getString(0, output.length);
}

/** The value of the hexadecimal byte `code`, or -1 for any other byte (every byte of a non-ASCII character). */
internal inline function digitOf(code:Int):Int
	return if (code >= "0".code && code <= "9".code) code - "0".code else if (code >= "a".code
		&& code <= "f".code) code - "a".code + 10 else if (code >= "A".code && code <= "F".code)
		code - "A".code + 10 else -1;

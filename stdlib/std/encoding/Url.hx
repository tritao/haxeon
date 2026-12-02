package std.encoding;

import std.bytes.Bytes;
import std.text.StringBuilder;

/*
 * Text in a URL's components (RFC 3986), called as `Url.encodeComponent(text)` after `import std.encoding.Url;`: every
 * byte but the unreserved characters is written as `%` and two hexadecimal digits.
 */

/**
 * `text` as one component of a URL (a path segment, a query's name or value): its UTF-8 bytes, each but `A`-`Z`, `a`-`z`,
 * `0`-`9`, `-`, `.`, `_` and `~` written as `%XX`, as JavaScript's `encodeURIComponent` writes them but for `!*'()`.
 */
function encodeComponent(text:String):String {
	var bytes = text.utf8Bytes(), output = new StringBuilder();
	for (index in 0...bytes.length) {
		var byte = bytes.get(index);
		if (isUnreserved(byte))
			output.appendChar(byte);
		else {
			output.appendChar("%".code);
			output.appendChar(hexDigit(byte >> 4));
			output.appendChar(hexDigit(byte & 15));
		}
	}
	return output.toString();
}

/**
 * The text a URL component stands for: each `%XX` is the byte it names, and the bytes are read as UTF-8. A `%` without two
 * hexadecimal digits is `Invalid` at its position, and bytes that are not UTF-8 are `NotUtf8`. A `+` stays a `+`: forms
 * that write a space as `+` replace it before decoding.
 */
function decodeComponent(text:String):Result<String, DecodeError> {
	var source = text.utf8Bytes(), output = new std.bytes.BytesBuffer(), index = 0;
	while (index < source.length) {
		var byte = source.get(index);
		if (byte != "%".code) {
			output.addByte(byte);
			index++;
			continue;
		}
		var high = index + 1 < source.length ? hexValue(source.get(index + 1)) : -1,
			low = index + 2 < source.length ? hexValue(source.get(index + 2)) : -1;
		if (high < 0 || low < 0)
			return Err(Invalid(source.textIndex(index)));
		output.addByte((high << 4) | low);
		index += 3;
	}
	var bytes = output.getBytes();
	return isUtf8(bytes) ? Ok(bytes.toString()) : Err(NotUtf8);
}

/** The uppercase hexadecimal digit of the four-bit `value`, as RFC 3986 recommends for percent-encoding. */
internal inline function hexDigit(value:Int):Int
	return value < 10 ? "0".code + value : "A".code + value - 10;

internal function isUnreserved(byte:Int):Bool
	return byte >= "A".code && byte <= "Z".code || byte >= "a".code && byte <= "z".code || byte >= "0".code
		&& byte <= "9".code
		|| byte == "-".code || byte == ".".code || byte == "_".code || byte == "~".code;

internal function hexValue(byte:Int):Int
	return byte >= "0".code && byte <= "9".code ? byte - "0".code : byte >= "a".code
		&& byte <= "f".code ? byte - "a".code
		+ 10 : byte >= "A".code && byte <= "F".code ? byte - "A".code + 10 : -1;

/** Whether `bytes` are UTF-8: each sequence well formed and shortest, with no surrogate and no value past U+10FFFF. */
internal function isUtf8(bytes:Bytes):Bool {
	var index = 0;
	while (index < bytes.length) {
		var lead = bytes.get(index);
		var count = if (lead < 0x80) 0 else if (lead >= 0xC2 && lead <= 0xDF) 1 else if (lead >= 0xE0 && lead <= 0xEF) 2
			else if (lead >= 0xF0 && lead <= 0xF4) 3 else -1;
		if (count < 0 || index + count >= bytes.length && count > 0)
			return false;
		var value = count == 0 ? lead : lead & (0x3F >> count);
		for (offset in 1...count + 1) {
			var next = bytes.get(index + offset);
			if (next & 0xC0 != 0x80)
				return false;
			value = (value << 6) | (next & 0x3F);
		}
		if (count == 2 && (value < 0x800 || value >= 0xD800 && value <= 0xDFFF)
			|| count == 3 && (value < 0x10000 || value > 0x10FFFF))
			return false;
		index += count + 1;
	}
	return true;
}

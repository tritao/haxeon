package std.encoding;

import std.bytes.Bytes;
import std.text.StringBuilder;

/*
 * Bytes as text of 64 characters (RFC 4648), called as `Base64.encode(bytes)` after `import std.encoding.Base64;`. Each
 * three bytes are four characters; `=` pads the last group to four.
 */

/** `bytes` in Base64 of `alphabet`, padded with `=` to a multiple of four characters unless `padding` is false. */
function encode(bytes:Bytes, alphabet:Base64Alphabet = Standard, padding:Bool = true):String {
	var output = new StringBuilder(), length = bytes.length, index = 0;
	while (index + 2 < length) {
		var value = (bytes.get(index) << 16) | (bytes.get(index + 1) << 8) | bytes.get(index + 2);
		output.appendChar(characterOf((value >> 18) & 63, alphabet));
		output.appendChar(characterOf((value >> 12) & 63, alphabet));
		output.appendChar(characterOf((value >> 6) & 63, alphabet));
		output.appendChar(characterOf(value & 63, alphabet));
		index += 3;
	}
	var remaining = length - index;
	if (remaining > 0) {
		var value = bytes.get(index) << 16;
		if (remaining == 2)
			value |= bytes.get(index + 1) << 8;
		output.appendChar(characterOf((value >> 18) & 63, alphabet));
		output.appendChar(characterOf((value >> 12) & 63, alphabet));
		if (remaining == 2)
			output.appendChar(characterOf((value >> 6) & 63, alphabet));
		if (padding)
			output.append(remaining == 1 ? "==" : "=");
	}
	return output.toString();
}

/** `bytes` in URL-safe Base64 (`-` and `_`, RFC 4648 section 5), unpadded unless `padding` is true. */
function encodeUrl(bytes:Bytes, padding:Bool = false):String
	return encode(bytes, UrlSafe, padding);

/**
 * The bytes that `text`, in Base64 of `alphabet`, stands for. Padding is read when it is there and not required when it
 * is not; a `=` anywhere but at the end, or a character not of the alphabet, is `Invalid` at its position, and a length
 * no bytes give is `Truncated`.
 */
function decode(text:String, alphabet:Base64Alphabet = Standard):Result<Bytes, DecodeError> {
	// Read from the text's UTF-8 bytes. Every byte before one that fails is an ASCII digit, so where it fails is a code point.
	var source = text.utf8Bytes(), length = source.length, end = length;
	while (end > 0 && length - end < 2 && source.get(end - 1) == "=".code)
		end--;
	if (end < length && length % 4 != 0)
		return Err(Invalid(source.textIndex(end)));
	var output = Bytes.alloc((end * 6 / 8).toInt()), accumulator = 0, bits = 0, position = 0;
	for (index in 0...end) {
		var digit = digitOf(source.get(index), alphabet);
		if (digit < 0)
			return Err(Invalid(source.textIndex(index)));
		accumulator = (accumulator << 6) | digit;
		bits += 6;
		if (bits >= 8) {
			bits -= 8;
			output.set(position++, (accumulator >> bits) & 0xFF);
		}
	}
	// A character past a group of four holds 6 bits, less than a byte: checked after the characters, which say more.
	return end % 4 == 1 ? Err(Truncated) : Ok(output);
}

/** The bytes that `text`, in URL-safe Base64 (`-` and `_`, RFC 4648 section 5), stands for. */
function decodeUrl(text:String):Result<Bytes, DecodeError>
	return decode(text, UrlSafe);

/** The character of the six-bit `value` in `alphabet`: `digitOf` the other way. */
internal function characterOf(value:Int, alphabet:Base64Alphabet):Int
	return if (value < 26) "A".code + value else if (value < 52) "a".code + value - 26 else if (value < 62)
		"0".code + value - 52 else switch alphabet {
			case Standard: value == 62 ? "+".code : "/".code;
			case UrlSafe: value == 62 ? "-".code : "_".code;
		};

/** The value of the byte `code` in `alphabet`, or -1 for any other byte (every byte of a non-ASCII character). */
internal function digitOf(code:Int, alphabet:Base64Alphabet):Int {
	if (code >= "A".code && code <= "Z".code)
		return code - "A".code;
	if (code >= "a".code && code <= "z".code)
		return code - "a".code + 26;
	if (code >= "0".code && code <= "9".code)
		return code - "0".code + 52;
	return switch alphabet {
		case Standard: code == "+".code ? 62 : code == "/".code ? 63 : -1;
		case UrlSafe: code == "-".code ? 62 : code == "_".code ? 63 : -1;
	};
}

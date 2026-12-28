package haxeon.http;

import std.bytes.Bytes;
import std.encoding.Url;
import std.text.StringBuilder;
import std.text.Utf8Bytes;

/** Text a client sent in a request's head, which no rule makes UTF-8. */
internal class HttpText {
	/**
	 * `size` of `bytes` from `offset` as text: UTF-8, or Latin-1 when they are not, as HTTP's historical header text is
	 * (RFC 9110, section 5.5). It never fails, so a client cannot raise an exception in the program's event loop by the
	 * bytes it sends.
	 */
	public static function decode(bytes:Bytes, offset:Int, size:Int):String {
		if (size == 0)
			return "";
		var text = bytes.getString(offset, size);
		// Decoding stops at the first byte that is not UTF-8.
		return text.byteLength() == size ? text : latin1(bytes, offset, size);
	}

	/** All of `bytes` as text. */
	public static function decodeAll(bytes:Bytes):String
		return decode(bytes, 0, bytes.length);

	/** Whether the bytes from `offset` are the header name `name`, of as many bytes, in any ASCII case. */
	public static function sameName(bytes:Bytes, offset:Int, name:Utf8Bytes):Bool {
		for (index in 0...name.length) {
			if (lowerAscii(bytes.get(offset + index)) != lowerAscii(name.get(index)))
				return false;
		}
		return true;
	}

	static inline function lowerAscii(byte:Int):Int
		return byte >= "A".code && byte <= "Z".code ? byte + 32 : byte;

	/**
	 * The first value of `name` in the query that starts at byte `start` of `target`, decoded, or null. It copies only what
	 * it returns, and the names that are escaped.
	 */
	public static function queryValue(target:String, start:Int, name:String):Null<String> {
		var bytes = target.utf8Bytes(), wanted = name.utf8Bytes();
		while (start < bytes.length) {
			var end = start, equals = -1, nameEscaped = false, escaped = false;
			while (end < bytes.length) {
				var byte = bytes.get(end);
				if (byte == "&".code)
					break;
				if (byte == "=".code && equals < 0) {
					equals = end;
					nameEscaped = escaped;
					escaped = false;
				} else if (byte == "%".code || byte == "+".code)
					escaped = true;
				end++;
			}
			if (equals < 0) {
				if (escaped ? formText(bytes, start, end, true) == name : holds(bytes, start, end, wanted))
					return "";
			} else if (nameEscaped ? formText(bytes, start, equals, true) == name : holds(bytes, start, equals, wanted))
				return formText(bytes, equals + 1, end, escaped);
			start = end + 1;
		}
		return null;
	}

	static function holds(bytes:Utf8Bytes, start:Int, end:Int, name:Utf8Bytes):Bool {
		if (end - start != name.length)
			return false;
		for (index in 0...name.length) {
			if (bytes.get(start + index) != name.get(index))
				return false;
		}
		return true;
	}

	/** A form's text between two offsets of `bytes`, both beside ASCII separators or at the ends. */
	static function formText(bytes:Utf8Bytes, start:Int, end:Int, escaped:Bool):String {
		var raw = bytes.text.slice(bytes.textIndex(start), bytes.textIndex(end));
		return escaped ? Url.decodeComponent(raw.replace("+", " ")).unwrapOr(raw) : raw;
	}

	static function latin1(bytes:Bytes, offset:Int, size:Int):String {
		var text = StringBuilder();
		for (index in offset...offset + size)
			text.append(String.fromCharCode(bytes.get(index)));
		return text.toString();
	}
}

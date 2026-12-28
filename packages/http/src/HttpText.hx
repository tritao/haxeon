package haxeon.http;

import std.bytes.Bytes;
import std.text.StringBuilder;

/** Text a client sent in a request's head, which no rule makes UTF-8. */
internal class HttpText {
	/**
	 * `bytes` as text: UTF-8, or Latin-1 when they are not, as HTTP's historical header text is (RFC 9110, section 5.5).
	 * It never fails, so a client cannot raise an exception in the program's event loop by the bytes it sends.
	 */
	public static function decode(bytes:Bytes):String {
		if (bytes.length == 0)
			return "";
		var text = bytes.getString(0, bytes.length);
		// Decoding stops at the first byte that is not UTF-8.
		return text.byteLength() == bytes.length ? text : latin1(bytes);
	}

	static function latin1(bytes:Bytes):String {
		var text = StringBuilder();
		for (index in 0...bytes.length)
			text.append(String.fromCharCode(bytes.get(index)));
		return text.toString();
	}
}

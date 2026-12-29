/*
 * Copyright (C)2005-2019 Haxe Foundation
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 * IN THE SOFTWARE.
 */
import std.text.StringBuilder;

#if !wasm
@:pure
@:hlNative("haxeon_runtime", "__string_starts_with")
internal extern function stringToolsStartsWith(s:String, start:String):Bool;

@:pure
@:hlNative("haxeon_runtime", "__string_ends_with")
internal extern function stringToolsEndsWith(s:String, end:String):Bool;

@:hlNative("haxeon_runtime", "__string_replace")
internal extern function stringToolsReplace(s:String, sub:String, by:String):String;

@:hlNative("haxeon_runtime", "__string_ltrim")
internal extern function stringToolsLtrim(s:String):String;

@:hlNative("haxeon_runtime", "__string_trim")
internal extern function stringToolsTrim(s:String):String;

@:hlNative("haxeon_runtime", "__string_is_space")
internal extern function stringToolsIsSpace(s:String, pos:Int):Bool;
#else
@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function stringToolsUtf8Length(text:String):Int;

@:hlNative("haxeon_runtime", "__string_byte_at")
internal extern function stringToolsByteAt(text:String, offset:Int):Int;

// Wasm implements these in Haxe with the HashLink runtime's semantics.
internal function stringToolsStartsWith(s:String, start:String):Bool {
	var sNull:Null<String> = s, startNull:Null<String> = start;
	var sLen = sNull == null ? 0 : stringToolsUtf8Length(sNull);
	var startLen = startNull == null ? 0 : stringToolsUtf8Length(startNull);
	if (startLen > sLen)
		return false;
	for (index in 0...startLen)
		if (stringToolsByteAt(s, index) != stringToolsByteAt(start, index))
			return false;
	return true;
}

internal function stringToolsEndsWith(s:String, end:String):Bool {
	var sNull:Null<String> = s, endNull:Null<String> = end;
	var sLen = sNull == null ? 0 : stringToolsUtf8Length(sNull);
	var endLen = endNull == null ? 0 : stringToolsUtf8Length(endNull);
	if (endLen > sLen)
		return false;
	var offset = sLen - endLen;
	for (index in 0...endLen)
		if (stringToolsByteAt(s, offset + index) != stringToolsByteAt(end, index))
			return false;
	return true;
}

internal function stringToolsReplace(s:String, sub:String, by:String):String
	return sub.length == 0 ? s.split("").join(by) : s.split(sub).join(by);

internal function stringToolsLtrim(s:String):String {
	var start = 0;
	while (start < s.length && s.charCodeAt(start) <= 32)
		start++;
	return s.substring(start);
}

internal function stringToolsTrim(s:String):String {
	var start = 0, end = s.length;
	while (start < end && s.charCodeAt(start) <= 32)
		start++;
	while (end > start && s.charCodeAt(end - 1) <= 32)
		end--;
	return s.substring(start, end);
}

internal function stringToolsIsSpace(s:String, pos:Int):Bool {
	if (pos < 0 || pos >= s.length)
		return false;
	var code = s.charCodeAt(pos);
	return (code > 8 && code < 14) || code == 32;
}
#end

/**
 * Helpers for strings: tests, trimming, padding, replacing, escaping and number formatting. Use them as `s.trim()` with
 * `using StringTools`.
 */
class StringTools {
	/** Whether `value` occurs in `s`. */
	public static inline function contains(s:String, value:String):Bool {
		return s.indexOf(value) != -1;
	}

	/** Whether `s` begins with `start`. */
	public static inline function startsWith(s:String, start:String):Bool {
		return stringToolsStartsWith(s, start);
	}

	/** Whether `s` ends with `end`. */
	public static inline function endsWith(s:String, end:String):Bool {
		return stringToolsEndsWith(s, end);
	}

	/**
	 * `s` with each occurrence of `sub` replaced by `by`, left to right without overlap. An empty `sub` puts `by`
	 * between every two characters.
	 */
	public static inline function replace(s:String, sub:String, by:String):String {
		return stringToolsReplace(s, sub, by);
	}

	/** `s` without its leading characters up to space (code 32 and below). */
	public static inline function ltrim(s:String):String {
		return stringToolsLtrim(s);
	}

	/** `s` without its trailing whitespace, as `isSpace` defines it. */
	public static function rtrim(s:String):String {
		var length = s.length;
		var removed = 0;
		while (removed < length && isSpace(s, length - removed - 1))
			removed++;
		return removed == 0 ? s : s.substr(0, length - removed);
	}

	/** `s` without its leading and trailing characters up to space (code 32 and below). */
	public static inline function trim(s:String):String {
		return stringToolsTrim(s);
	}

	/** `s` with `c` repeated before it until it is at least `length` long; `s` itself when `c` is empty. */
	public static function lpad(s:String, c:String, length:Int):String {
		if (c.length == 0)
			return s;
		var buffer = new StringBuilder();
		var padding = length - s.length;
		var added = 0;
		while (added < padding) {
			buffer.append(c);
			added += c.length;
		}
		buffer.append(s);
		return buffer.toString();
	}

	/** `s` with `c` repeated after it until it is at least `length` long; `s` itself when `c` is empty. */
	public static function rpad(s:String, c:String, length:Int):String {
		if (c.length == 0)
			return s;
		var buffer = new StringBuilder();
		buffer.append(s);
		var written = s.length;
		while (written < length) {
			buffer.append(c);
			written += c.length;
		}
		return buffer.toString();
	}

	/**
	 * `n` in uppercase hexadecimal, a negative one as its unsigned 32-bit value, padded with zeros to `digits` when
	 * given.
	 */
	public static function hex(n:Int, ?digits:Int):String {
		var result = "";
		var characters = "0123456789ABCDEF";
		do {
			result = characters.charAt(n & 15) + result;
			n = n >>> 4;
		} while (n > 0);
		if (digits != null)
			while (result.length < digits)
				result = "0" + result;
		return result;
	}

	/**
	 * Whether the character at `pos` of `s` is whitespace: a tab, line feed, vertical tab, form feed, carriage return
	 * or space. False outside `s`.
	 */
	public static inline function isSpace(s:String, pos:Int):Bool {
		return stringToolsIsSpace(s, pos);
	}

	/**
		Escapes `&`, `<` and `>` as HTML entities, plus `"` and `'` when `quotes` is true.
		Characters are copied as UTF-16 code units, so non-ASCII text passes through unchanged.
	 **/
	public static function htmlEscape(s:String, ?quotes:Bool):String {
		var escapeQuotes = quotes == true, buf = new StringBuilder(), start = 0;
		for (index in 0...s.length) {
			var entity = switch s.charCodeAt(index) {
				case '&'.code: "&amp;";
				case '<'.code: "&lt;";
				case '>'.code: "&gt;";
				case '"'.code if (escapeQuotes): "&quot;";
				case '\''.code if (escapeQuotes): "&#039;";
				default: null;
			};
			if (entity != null) {
				buf.append(s.substr(start, index - start));
				buf.append(entity);
				start = index + 1;
			}
		}
		buf.append(s.substr(start, s.length - start));
		return buf.toString();
	}

	/** Unescapes the entities produced by `htmlEscape`; `htmlUnescape(htmlEscape(s)) == s` always holds. */
	public static function htmlUnescape(s:String):String {
		return s.split("&gt;")
			.join(">")
			.split("&lt;")
			.join("<")
			.split("&quot;")
			.join('"')
			.split("&#039;")
			.join("'")
			.split("&amp;")
			.join("&");
	}

	/** Returns the UTF-16 code unit at `index`, or `-1` when `index` is outside the string. */
	public static inline function fastCodeAt(s:String, index:Int):Int {
		return s.charCodeAt(index);
	}

	/** Returns the UTF-16 code unit at `index`; `index` must be inside the string. */
	public static inline function unsafeCodeAt(s:String, index:Int):Int {
		return s.charCodeAt(index);
	}

	/** Each index of `s` with its UTF-16 code unit, as Haxe's `haxe.iterators.StringKeyValueIterator`. */
	public static function keyValueIterator(s:String):KeyValueIterator<Int, Int> {
		var offset = 0;
		return {hasNext: () -> offset < s.length, next: () -> {key: offset, value: unsafeCodeAt(s, offset++)}};
	}

	/** Tells whether `c`, as returned by `fastCodeAt`, marks the end of the string. */
	public static inline function isEof(c:Int):Bool {
		return c == -1;
	}
}

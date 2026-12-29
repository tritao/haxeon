package std.builtin;

import std.text.Storage;
import std.text.TextIndex;
import std.text.TextIterators.CodePointIterator;
import std.text.TextIterators.GraphemeIterator;
import std.text.TextIterators.TextIndexIterator;
import std.text.TextIterators.Utf16UnitIterator;
import std.text.unicode.CaseMapping;

#if !wasm
/** The runtime's lowercasing of ASCII letters, every other code point kept: `toLowerCase` for ASCII text. */
@:hlNative("haxeon_runtime", "__string_to_lower_case")
internal extern function asciiLowerCase(text:String):String;

/** The runtime's uppercasing of ASCII letters, every other code point kept. */
@:hlNative("haxeon_runtime", "__string_to_upper_case")
internal extern function asciiUpperCase(text:String):String;
#else
/** Lowercases ASCII letters in `text`, copying every other byte unchanged. */
internal function asciiLowerCase(text:String):String {
	var len = Storage.end(text), bytes = std.bytes.Bytes.alloc(len);
	for (index in 0...len) {
		var code = Storage.byteAt(text, index);
		if (code >= 65 && code <= 90)
			code += 32;
		bytes.set(index, code);
	}
	return bytes.toString();
}

/** Uppercases ASCII letters in `text`, copying every other byte unchanged. */
internal function asciiUpperCase(text:String):String {
	var len = Storage.end(text), bytes = std.bytes.Bytes.alloc(len);
	for (index in 0...len) {
		var code = Storage.byteAt(text, index);
		if (code >= 97 && code <= 122)
			code -= 32;
		bytes.set(index, code);
	}
	return bytes.toString();
}
#end

/**
	The String methods, receiver first (ADR 0020). The compiler implements those declared `extern`; a call of any other,
	`text.name(arguments)`, is typed as `StringMethods.name(text, arguments)`, so adding a string method means adding a function
	here.

	The Haxe-style methods, which count UTF-16 code units, are Haxe's API: only a program built with `--compat=haxe` calls
	them (`compiler.types.typing.HaxeStringApi`). Every other method takes and answers `TextIndex` positions (ADR 0012). Whitespace is a space, a tab, a line feed, a vertical tab, a form feed or a carriage
	return.
 **/
class StringMethods {
	/**
		`String.fromCharCode(code)`: the one-character String of code point `code` (ADR 0007 section 26). The compiler types
		each call in place, this body's too; the body is what the function is as a value.
	 **/
	@:onType public static function fromCharCode(code:Int):String
		return String.fromCharCode(code);

	/** `text.charAt(index)`: the code unit at `index` as a String, empty when `index` is outside `text`. */
	public static extern function charAt(text:String, index:Int):String;

	/** `text.charCodeAt(index)`: the code unit at `index`. */
	public static extern function charCodeAt(text:String, index:Int):Int;

	/**
		`text.indexOf(str, startIndex)`: the position of the first occurrence of `str` at or after `startIndex` (the start when
		omitted), or -1.
	 **/
	public static extern function indexOf(text:String, str:String, ?startIndex:Int):Int;

	/**
		`text.lastIndexOf(str, startIndex)`: the position of the last occurrence of `str` at or before `startIndex` (the end
		when omitted), or -1.
	 **/
	public static extern function lastIndexOf(text:String, str:String, ?startIndex:Int):Int;

	/**
		`text.substr(pos, len)`: the `len` code units from `pos` (to the end when omitted). A negative `pos` counts from the end
		and a negative `len` selects nothing.
	 **/
	public static extern function substr(text:String, pos:Int, ?len:Int):String;

	/** `text.substring(startIndex, endIndex)`: the code units from `startIndex` up to `endIndex` (the end when omitted). */
	public static extern function substring(text:String, startIndex:Int, ?endIndex:Int):String;

	/** `text.split(delimiter)`: the parts of `text` between the occurrences of `delimiter`. */
	public static extern function split(text:String, delimiter:String):Array<String>;

	/** `text.startsWith(prefix)`: whether `text` begins with `prefix`; every text begins with the empty one. */
	@:noGc public static function startsWith(text:String, prefix:String):Bool {
		var length = Storage.end(prefix);
		return length <= Storage.end(text) && Storage.matchesAt(text, prefix, 0, length);
	}

	/** `text.endsWith(suffix)`: whether `text` ends with `suffix`; every text ends with the empty one. */
	@:noGc public static function endsWith(text:String, suffix:String):Bool {
		var length = Storage.end(suffix), at = Storage.end(text) - length;
		return at >= 0 && Storage.matchesAt(text, suffix, at, length);
	}

	/** `text.removePrefix(prefix)`: `text` without `prefix` when it begins with it, else `text` as it is. */
	public static function removePrefix(text:String, prefix:String):String
		return startsWith(text, prefix) ? Storage.slice(text, Storage.end(prefix), Storage.end(text)) : text;

	/** `text.removeSuffix(suffix)`: `text` without `suffix` when it ends with it, else `text` as it is. */
	public static function removeSuffix(text:String, suffix:String):String {
		var textEnd = Storage.end(text), suffixEnd = Storage.end(suffix);
		return suffixEnd > 0 && suffixEnd <= textEnd && Storage.matchesAt(text, suffix, textEnd - suffixEnd, suffixEnd)
			? Storage.slice(text, 0, textEnd - suffixEnd)
			: text;
	}

	/** `text.isEmpty()`: whether `text` has no text. */
	@:noGc public static inline function isEmpty(text:String):Bool
		return Storage.end(text) == 0;

	/** `text.trim()`: `text` without the whitespace at its start and end. */
	public static function trim(text:String):String {
		var start = 0, end = Storage.end(text), length = end;
		while (start < end && isSpace(Storage.byteAt(text, start)))
			start++;
		while (end > start && isSpace(Storage.byteAt(text, end - 1)))
			end--;
		return start == 0 && end == length ? text : Storage.slice(text, start, end);
	}

	/** `text.trimStart()`: `text` without the whitespace at its start. */
	public static function trimStart(text:String):String {
		var start = 0, length = Storage.end(text);
		while (start < length && isSpace(Storage.byteAt(text, start)))
			start++;
		return start == 0 ? text : Storage.slice(text, start, length);
	}

	/** `text.trimEnd()`: `text` without the whitespace at its end. */
	public static function trimEnd(text:String):String {
		var end = Storage.end(text), length = end;
		while (end > 0 && isSpace(Storage.byteAt(text, end - 1)))
			end--;
		return end == length ? text : Storage.slice(text, 0, end);
	}

	/**
		`text.replace(from, to)`: `text` with every occurrence of `from` replaced by `to`, searching on after each replacement, so
		replacements never overlap. Replacing an empty string is a misuse: it throws.
	 **/
	public static function replace(text:String, from:String, to:String):String {
		var length = Storage.end(from);
		if (length == 0)
			throw Exception("the text to replace is empty");
		var found = Storage.find(text, from, 0);
		if (found < 0)
			return text;
		var result = std.text.StringBuilder(), start = 0;
		while (found >= 0) {
			result.appendBytes(text, start, found);
			result.append(to);
			start = found + length;
			found = Storage.find(text, from, start);
		}
		result.appendBytes(text, start, Storage.end(text));
		return result.toString();
	}

	/**
		`text.padStart(width, fill)`: `text` with copies of `fill` (a space by default) before it to `width` code points, the last
		copy cut where it would pass `width`: `"7".padStart(3, "0")` is `"007"`. A text already as wide is returned as it is,
		never cut. An empty `fill` is a misuse: it throws.
	 **/
	public static function padStart(text:String, width:Int, fill:String = " "):String {
		var size = codePointCount(text);
		return size >= width ? text : padding(width - size, fill) + text;
	}

	/** `text.padEnd(width, fill)`: as `padStart`, with the copies of `fill` after `text`: `"ab".padEnd(5, "-=")` is `"ab-=-"`. */
	public static function padEnd(text:String, width:Int, fill:String = " "):String {
		var size = codePointCount(text);
		return size >= width ? text : text + padding(width - size, fill);
	}

	/** `text.repeat(count)`: `count` copies of `text`, joined; a negative count is a misuse: it throws. */
	public static function repeat(text:String, count:Int):String {
		if (count < 0)
			throw Exception('the repeat count $count is negative');
		var result = std.text.StringBuilder();
		for (_ in 0...count)
			result.append(text);
		return result.toString();
	}

	/**
		`text.lines()`: the lines of `text`, split at each line feed, each without its line feed or a carriage return before it.
		A line feed at the very end ends the last line, and starts no empty one: `"a\nb\n"` has two lines, `""` none.
	 **/
	public static function lines(text:String):Array<String> {
		var result:Array<String> = [], start = 0, length = Storage.end(text);
		while (start < length) {
			var end = Storage.find(text, "\n", start), next = end < 0 ? length : end + 1;
			if (end < 0)
				end = length;
			if (end > start && Storage.byteAt(text, end - 1) == "\r".code)
				end--;
			result.push(Storage.slice(text, start, end));
			start = next;
		}
		return result;
	}

	/** `text.startIndex()`: the index before the first code point of `text`. */
	public static function startIndex(text:String):TextIndex
		return TextIndex(0);

	/** `text.endIndex()`: the index after the last code point of `text`; the start index of an empty text. */
	public static function endIndex(text:String):TextIndex
		return TextIndex(Storage.end(text));

	/** `text.indexAfter(index)`: the index after the code point that starts at `index`; at the end index it throws. */
	public static function indexAfter(text:String, index:TextIndex):TextIndex {
		var offset = boundary(text, index, "indexAfter");
		if (offset == Storage.end(text))
			throw Exception("no index comes after the end of the text");
		return TextIndex(Storage.next(text, offset));
	}

	/** `text.indexBefore(index)`: the index before the code point that ends at `index`; at the start index it throws. */
	public static function indexBefore(text:String, index:TextIndex):TextIndex {
		var offset = boundary(text, index, "indexBefore");
		if (offset == 0)
			throw Exception("no index comes before the start of the text");
		return TextIndex(Storage.previous(text, offset));
	}

	/** `text.codePointAt(index)`: the code point that starts at `index`; at the end index it throws. */
	public static function codePointAt(text:String, index:TextIndex):Int {
		var offset = boundary(text, index, "codePointAt");
		if (offset == Storage.end(text))
			throw Exception("no code point is at the end of the text");
		return Storage.codePointAt(text, offset);
	}

	/**
		`text.find(needle, from)`: the index where the first occurrence of `needle` starts, at `from` (the start by default) or
		after it; null when there is none. The empty needle is found at `from`.
	 **/
	public static function find(text:String, needle:String, ?from:TextIndex):Null<TextIndex> {
		var found = Storage.find(text, needle, from == null ? 0 : boundary(text, from, "find"));
		return found < 0 ? null : TextIndex(found);
	}

	/** `text.contains(needle)`: whether `needle` occurs in `text`; every text contains the empty one. */
	public static inline function contains(text:String, needle:String):Bool
		return Storage.find(text, needle, 0) >= 0;

	/**
		`text.findLast(needle, before)`: the index where the last occurrence of `needle` that ends at `before` (the end by
		default) or before it starts; null when there is none.
	 **/
	public static function findLast(text:String, needle:String, ?before:TextIndex):Null<TextIndex> {
		var found = Storage.findLast(text, needle,
			before == null ? Storage.end(text) : boundary(text, before, "findLast"));
		return found < 0 ? null : TextIndex(found);
	}

	/**
		`text.splitOnce(delimiter)`: `{before, after}` around the first occurrence of `delimiter` in `text`, or null when
		there is none. An empty `delimiter` splits at the start (`before` is `""`, `after` is `text`).
	 **/
	public static function splitOnce(text:String, delimiter:String):Null<{before:String, after:String}> {
		var found = Storage.find(text, delimiter, 0);
		if (found < 0)
			return null;
		var end = Storage.end(text), after = found + Storage.end(delimiter);
		return {
			before: found == 0 ? "" : Storage.slice(text, 0, found),
			after: after == end ? "" : (after == 0 ? text : Storage.slice(text, after, end))
		};
	}

	/**
		`text.splitOnceLast(delimiter)`: `{before, after}` around the last occurrence of `delimiter` in `text`, or null
		when there is none. An empty `delimiter` splits at the end (`before` is `text`, `after` is `""`).
	 **/
	public static function splitOnceLast(text:String, delimiter:String):Null<{before:String, after:String}> {
		var end = Storage.end(text), found = Storage.findLast(text, delimiter, end);
		if (found < 0)
			return null;
		var after = found + Storage.end(delimiter);
		return {
			before: found == 0 ? "" : (found == end ? text : Storage.slice(text, 0, found)),
			after: after == end ? "" : Storage.slice(text, after, end)
		};
	}

	/** `text.slice(from, to)`: the text between the indices `from` and `to` (the end by default); `to` before `from` throws. */
	public static function slice(text:String, from:TextIndex, ?to:TextIndex):String {
		var end = Storage.end(text),
			start = boundary(text, from, "slice"),
			stop = to == null ? end : boundary(text, to, "slice");
		if (stop < start)
			throw Exception("the end index comes before the start index");
		return start == 0 && stop == end ? text : Storage.slice(text, start, stop);
	}

	/** `text.byteLength()`: how many bytes `text` takes as UTF-8. */
	@:noGc public static function byteLength(text:String):Int
		return Storage.byteLength(text);

	/** `text.codePointCount()`: how many code points `text` holds. */
	@:noGc public static function codePointCount(text:String):Int {
		var count = 0, offset = 0, end = Storage.end(text);
		while (offset < end) {
			offset = Storage.next(text, offset);
			count++;
		}
		return count;
	}

	/** `text.codePoints()`: an iterator of the code points of `text`, in order. */
	public static inline function codePoints(text:String):CodePointIterator
		return CodePointIterator(text);

	/**
		`text.utf8Bytes()`: the UTF-8 bytes of `text`, read in place, for the formats that are bytes (hexadecimal, Base64,
		percent-encoding). It is `text` itself: nothing is copied or allocated.
	 **/
	public static inline function utf8Bytes(text:String):std.text.Utf8Bytes
		return std.text.Utf8Bytes(text);

	/**
		`text.utf16Units()`: an iterator of the UTF-16 code units of `text`, in order, a code point above 0xFFFF as its two
		surrogates. For the edges that speak UTF-16 (a platform's text APIs, LSP positions), not for reading text.
	 **/
	public static inline function utf16Units(text:String):Utf16UnitIterator
		return Utf16UnitIterator(text);

	/** `text.indices()`: an iterator of the index where each code point of `text` starts, in order. */
	public static inline function indices(text:String):TextIndexIterator
		return TextIndexIterator(text);

	/**
		`text.graphemes()`: an iterator of the user-perceived characters of `text` (UAX #29 extended grapheme clusters), in
		order, each as the text it spans: `"e\u0301🇵🇹"` is `"é"` (e and a combining accent) and the flag.
	 **/
	public static inline function graphemes(text:String):GraphemeIterator
		return GraphemeIterator(text);

	/**
		`text.toLowerCase()`: `text` lowercased by Unicode's default case conversion, the same on every target: `"ÀÉ"` is
		`"àé"`, and a capital sigma ending a word becomes `ς`. ASCII text maps its letters in the runtime.
	 **/
	public static function toLowerCase(text:String):String
		return Storage.isAscii(text) ? asciiLowerCase(text) : CaseMapping.lower(text);

	/** `text.toUpperCase()`: `text` uppercased by Unicode's default case conversion: `"straße"` is `"STRASSE"`. */
	public static function toUpperCase(text:String):String
		return Storage.isAscii(text) ? asciiUpperCase(text) : CaseMapping.upper(text);

	/** The offset of `index`, which must be in `text` and not inside a code point. */
	static function boundary(text:String, index:TextIndex, method:String):Int {
		var offset = index.offset();
		if (offset < 0 || offset > Storage.end(text))
			throw Exception('String.$method: the index is outside the text');
		if (!Storage.isBoundary(text, offset))
			throw Exception('String.$method: the index is inside a code point');
		return offset;
	}

	static function isSpace(code:Int):Bool
		return code == " ".code || code >= 9 && code <= 13;

	/** `count` code points of `fill` repeated, the last copy cut short. */
	static function padding(count:Int, fill:String):String {
		if (Storage.end(fill) == 0)
			throw Exception("String padding: the fill is empty");
		var result = std.text.StringBuilder(), remaining = count;
		while (remaining > 0)
			for (code in codePoints(fill)) {
				if (remaining == 0)
					break;
				result.appendChar(code);
				remaining--;
			}
		return result.toString();
	}
}

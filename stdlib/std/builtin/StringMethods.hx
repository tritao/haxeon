package std.builtin;

import std.text.TextIndex;

/**
	String methods written in Haxe instead of built into the compiler. A call `text.name(arguments)` that the compiler does not
	implement natively is typed as `StringMethods.name(text, arguments)`, so adding a string method means adding a function here.

	The Haxe-style methods count code units, as `String.length` does: UTF-16 units on every target (Wasm counts them over its
	UTF-8 storage). Positions are `TextIndex` values in the methods that take or answer one (ADR 0012). Whitespace is a space, a tab, a line feed, a vertical tab, a form feed or a carriage
	return.
**/
class StringMethods {
	/** `text.startsWith(prefix)`: whether `text` begins with `prefix`; every text begins with the empty one. */
	public static function startsWith(text:String, prefix:String):Bool
		return text.length >= prefix.length && matchesAt(text, prefix, 0);

	/** `text.endsWith(suffix)`: whether `text` ends with `suffix`; every text ends with the empty one. */
	public static function endsWith(text:String, suffix:String):Bool
		return text.length >= suffix.length && matchesAt(text, suffix, text.length - suffix.length);

	/** `text.isEmpty()`: whether `text` has no code units. */
	public static function isEmpty(text:String):Bool
		return text.length == 0;

	/** `text.trim()`: `text` without the whitespace at its start and end. */
	public static function trim(text:String):String {
		var start = 0, end = text.length;
		while (start < end && isSpace(text.charCodeAt(start)))
			start++;
		while (end > start && isSpace(text.charCodeAt(end - 1)))
			end--;
		return start == 0 && end == text.length ? text : text.substring(start, end);
	}

	/** `text.trimStart()`: `text` without the whitespace at its start. */
	public static function trimStart(text:String):String {
		var start = 0;
		while (start < text.length && isSpace(text.charCodeAt(start)))
			start++;
		return start == 0 ? text : text.substring(start);
	}

	/** `text.trimEnd()`: `text` without the whitespace at its end. */
	public static function trimEnd(text:String):String {
		var end = text.length;
		while (end > 0 && isSpace(text.charCodeAt(end - 1)))
			end--;
		return end == text.length ? text : text.substring(0, end);
	}

	/**
		`text.replace(from, to)`: `text` with every occurrence of `from` replaced by `to`, searching on after each replacement, so
		replacements never overlap. Replacing an empty string is a misuse: it throws.
	**/
	public static function replace(text:String, from:String, to:String):String {
		if (from.length == 0)
			throw new Exception("String.replace: the text to replace is empty");
		var found = text.indexOf(from);
		if (found < 0)
			return text;
		var result = new std.text.StringBuilder(), start = 0;
		while (found >= 0) {
			result.append(text.substring(start, found));
			result.append(to);
			start = found + from.length;
			found = text.indexOf(from, start);
		}
		result.append(text.substring(start));
		return result.toString();
	}

	/**
		`text.padStart(width, fill)`: `text` with copies of `fill` (a space by default) before it to `width` code units, the last
		copy cut where it would pass `width`: `"7".padStart(3, "0")` is `"007"`. A text already as wide is returned as it is,
		never cut. An empty `fill` is a misuse: it throws.
	**/
	public static function padStart(text:String, width:Int, fill:String = " "):String
		return text.length >= width ? text : padding(width - text.length, fill) + text;

	/** `text.padEnd(width, fill)`: as `padStart`, with the copies of `fill` after `text`: `"ab".padEnd(5, "-=")` is `"ab-=-"`. */
	public static function padEnd(text:String, width:Int, fill:String = " "):String
		return text.length >= width ? text : text + padding(width - text.length, fill);

	/** `text.repeat(count)`: `count` copies of `text`, joined; a negative count is a misuse: it throws. */
	public static function repeat(text:String, count:Int):String {
		if (count < 0)
			throw new Exception('String.repeat: the count $count is negative');
		var result = new std.text.StringBuilder();
		for (_ in 0...count)
			result.append(text);
		return result.toString();
	}

	/**
		`text.lines()`: the lines of `text`, split at each line feed, each without its line feed or a carriage return before it.
		A line feed at the very end ends the last line, and starts no empty one: `"a\nb\n"` has two lines, `""` none.
	**/
	public static function lines(text:String):Array<String> {
		var result:Array<String> = [], start = 0;
		while (start < text.length) {
			var end = text.indexOf("\n", start), next = end < 0 ? text.length : end + 1;
			if (end < 0)
				end = text.length;
			if (end > start && text.charCodeAt(end - 1) == "\r".code)
				end--;
			result.push(text.substring(start, end));
			start = next;
		}
		return result;
	}

	/** `text.startIndex()`: the index before the first code point of `text`. */
	public static function startIndex(text:String):TextIndex
		return new TextIndex(0);

	/** `text.endIndex()`: the index after the last code point of `text`; the start index of an empty text. */
	public static function endIndex(text:String):TextIndex
		return new TextIndex(text.length);

	/** `text.indexAfter(index)`: the index after the code point that starts at `index`; at the end index it throws. */
	public static function indexAfter(text:String, index:TextIndex):TextIndex {
		var offset = boundary(text, index, "indexAfter");
		if (offset == text.length)
			throw new Exception("String.indexAfter: the index is at the end of the text");
		return new TextIndex(offset + unitsAt(text, offset));
	}

	/** `text.indexBefore(index)`: the index before the code point that ends at `index`; at the start index it throws. */
	public static function indexBefore(text:String, index:TextIndex):TextIndex {
		var offset = boundary(text, index, "indexBefore");
		if (offset == 0)
			throw new Exception("String.indexBefore: the index is at the start of the text");
		return new TextIndex(offset >= 2 && isLowSurrogate(text.charCodeAt(offset - 1))
			&& isHighSurrogate(text.charCodeAt(offset - 2))
			? offset - 2 : offset - 1);
	}

	/** `text.codePointAt(index)`: the code point that starts at `index`; at the end index it throws. */
	public static function codePointAt(text:String, index:TextIndex):Int {
		var offset = boundary(text, index, "codePointAt");
		if (offset == text.length)
			throw new Exception("String.codePointAt: the index is at the end of the text");
		return codePointAtOffset(text, offset);
	}

	/**
		`text.find(needle, from)`: the index where the first occurrence of `needle` starts, at `from` (the start by default) or
		after it; null when there is none. The empty needle is found at `from`.
	**/
	public static function find(text:String, needle:String, ?from:TextIndex):Null<TextIndex> {
		var found = text.indexOf(needle, from == null ? 0 : boundary(text, from, "find"));
		return found < 0 ? null : new TextIndex(found);
	}

	/**
		`text.findLast(needle, before)`: the index where the last occurrence of `needle` that ends at `before` (the end by
		default) or before it starts; null when there is none.
	**/
	public static function findLast(text:String, needle:String, ?before:TextIndex):Null<TextIndex> {
		var limit = (before == null ? text.length : boundary(text, before, "findLast")) - needle.length;
		var found = limit < 0 ? -1 : text.lastIndexOf(needle, limit);
		return found < 0 ? null : new TextIndex(found);
	}

	/** `text.slice(from, to)`: the text between the indices `from` and `to` (the end by default); `to` before `from` throws. */
	public static function slice(text:String, from:TextIndex, ?to:TextIndex):String {
		var start = boundary(text, from, "slice"), end = to == null ? text.length : boundary(text, to, "slice");
		if (end < start)
			throw new Exception("String.slice: the end index comes before the start index");
		return start == 0 && end == text.length ? text : text.substring(start, end);
	}

	/** `text.byteLength()`: how many bytes `text` takes as UTF-8. */
	public static function byteLength(text:String):Int {
		var count = 0, offset = 0;
		while (offset < text.length) {
			var code = codePointAtOffset(text, offset);
			count += code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;
			offset += code < 0x10000 ? 1 : 2;
		}
		return count;
	}

	/** `text.codePointCount()`: how many code points `text` holds. */
	public static function codePointCount(text:String):Int {
		var count = 0, offset = 0;
		while (offset < text.length) {
			offset += unitsAt(text, offset);
			count++;
		}
		return count;
	}

	/** `text.codePoints()`: an iterator of the code points of `text`, in order. */
	public static function codePoints(text:String):Iterator<Int> {
		var offset = 0;
		return {hasNext: () -> offset < text.length,
			next: () -> {
				var code = codePointAtOffset(text, offset);
				offset += code < 0x10000 ? 1 : 2;
				code;
			}
		};
	}

	/** `text.indices()`: an iterator of the index where each code point of `text` starts, in order. */
	public static function indices(text:String):Iterator<TextIndex> {
		var offset = 0;
		return {hasNext: () -> offset < text.length,
			next: () -> {
				var index = new TextIndex(offset);
				offset += unitsAt(text, offset);
				index;
			}
		};
	}

	/** The offset of `index`, which must be in `text` and not inside a code point. */
	static function boundary(text:String, index:TextIndex, method:String):Int {
		var offset = index.offset();
		if (offset < 0 || offset > text.length)
			throw new Exception('String.$method: the index is outside the text');
		if (offset > 0 && offset < text.length && isLowSurrogate(text.charCodeAt(offset))
			&& isHighSurrogate(text.charCodeAt(offset - 1)))
			throw new Exception('String.$method: the index is inside a code point');
		return offset;
	}

	/** How many code units the code point at `offset` takes. */
	static function unitsAt(text:String, offset:Int):Int
		return offset + 1 < text.length && isHighSurrogate(text.charCodeAt(offset))
			&& isLowSurrogate(text.charCodeAt(offset + 1)) ? 2 : 1;

	/** The code point at `offset`; a surrogate without its pair stands for itself. */
	static function codePointAtOffset(text:String, offset:Int):Int {
		var code:Int = text.charCodeAt(offset);
		if (isHighSurrogate(code) && offset + 1 < text.length) {
			var low:Int = text.charCodeAt(offset + 1);
			if (isLowSurrogate(low))
				return 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
		}
		return code;
	}

	static function isHighSurrogate(code:Null<Int>):Bool
		return code != null && code >= 0xD800 && code <= 0xDBFF;

	static function isLowSurrogate(code:Null<Int>):Bool
		return code != null && code >= 0xDC00 && code <= 0xDFFF;

	static function matchesAt(text:String, part:String, offset:Int):Bool {
		for (index in 0...part.length)
			if (text.charCodeAt(offset + index) != part.charCodeAt(index))
				return false;
		return true;
	}

	static function isSpace(code:Null<Int>):Bool
		return code == " ".code || code != null && code >= 9 && code <= 13;

	/** `fill` repeated to exactly `count` code units, the last copy cut. */
	static function padding(count:Int, fill:String):String {
		if (fill.length == 0)
			throw new Exception("String padding: the fill is empty");
		var result = new std.text.StringBuilder();
		while (result.length < count)
			result.append(fill);
		var text = result.toString();
		return text.length > count ? text.substr(0, count) : text;
	}
}

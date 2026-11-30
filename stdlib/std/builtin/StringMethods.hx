package std.builtin;

/**
	String methods written in Haxe instead of built into the compiler. A call `text.name(arguments)` that the compiler does not
	implement natively is typed as `StringMethods.name(text, arguments)`, so adding a string method means adding a function here.

	They count code units, as `String.length` does: UTF-16 units on every target (Wasm counts them over its UTF-8 storage). Whitespace is a space, a tab, a line feed, a vertical tab, a form feed or a carriage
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

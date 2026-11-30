package std.text;

/*
 * Text laid out to a width and numbers written for people, called as `Format.padStart(text, 8)` after
 * `import std.text.Format;`. Widths count code units, as `String.length` does: one per character for most text.
 */

/** `text` with `fill` added before it to `width`; text already as long is returned as it is. */
function padStart(text:String, width:Int, fill:String = " "):String
	return text.length >= width ? text : repeated(fill, width - text.length) + text;

/** `text` with `fill` added after it to `width`; text already as long is returned as it is. */
function padEnd(text:String, width:Int, fill:String = " "):String
	return text.length >= width ? text : text + repeated(fill, width - text.length);

/** `text` in the middle of `width`, with `fill` on both sides, one more after than before when the space is odd. */
function center(text:String, width:Int, fill:String = " "):String {
	if (text.length >= width)
		return text;
	var space = width - text.length, before = space >> 1;
	return repeated(fill, before) + text + repeated(fill, space - before);
}

/** `value` with `separator` between each group of three digits: `grouped(1234567)` is `"1,234,567"`. */
function grouped(value:Int, separator:String = ","):String {
	var digits = Std.string(value), negative = StringTools.startsWith(digits, "-");
	if (negative)
		digits = digits.substr(1);
	var builder = new StringBuilder(), first = digits.length % 3;
	if (negative)
		builder.append("-");
	for (index in 0...digits.length) {
		if (index > 0 && (index - first) % 3 == 0)
			builder.append(separator);
		builder.appendChar(digits.charCodeAt(index));
	}
	return builder.toString();
}

/**
 * `value` in hexadecimal, lowercase, with at least `digits` digits (zeros before), its 32 bits as an unsigned number: `-1`
 * is `"ffffffff"`.
 */
function hex(value:Int, digits:Int = 1):String {
	var builder:Array<String> = [], remaining = value, count = 0;
	do {
		builder.unshift(HEX_DIGITS.charAt(remaining & 15));
		remaining = remaining >>> 4;
		count++;
	} while (remaining != 0 && count < 8);
	return padStart(builder.join(""), digits, "0");
}

internal final HEX_DIGITS = "0123456789abcdef";

/** `fill` repeated to `count` code units: a fill longer than one is cut at the end. */
internal function repeated(fill:String, count:Int):String {
	if (fill.length == 0)
		throw new Exception("std.text.Format: the fill is empty");
	var builder = new StringBuilder();
	while (builder.length < count)
		builder.append(fill);
	var text = builder.toString();
	return text.length > count ? text.substr(0, count) : text;
}

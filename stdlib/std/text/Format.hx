package std.text;

/*
 * Text laid out to a width and numbers written for people, called as `Format.center(text, 8)` after `import std.text.Format;`.
 * Widths count code units, as `String.length` does: one per character for most text. Padding to one side is a method of
 * `String`: `text.padStart(8)`, `text.padEnd(8)`.
 */

/** `text` in the middle of `width`, with `fill` on both sides, one more after than before when the space is odd. */
function center(text:String, width:Int, fill:String = " "):String {
	if (text.length >= width)
		return text;
	var before = (width - text.length) >> 1;
	return text.padStart(text.length + before, fill).padEnd(width, fill);
}

/** `value` with `separator` between each group of three digits: `grouped(1234567)` is `"1,234,567"`. */
function grouped(value:Int, separator:String = ","):String {
	var digits = Std.string(value), negative = digits.startsWith("-");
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
	return builder.join("").padStart(digits, "0");
}

internal final HEX_DIGITS = "0123456789abcdef";

package std.text;

/*
 * Text laid out to a width and numbers written for people, called as `Format.center(text, 8)` after `import std.text.Format;`.
 * Widths count code points (ADR 0012), as `padStart` and `padEnd` do. Padding to one side is a method of
 * `String`: `text.padStart(8)`, `text.padEnd(8)`.
 */

/** `text` in the middle of `width`, with `fill` on both sides, one more after than before when the space is odd. */
function center(text:String, width:Int, fill:String = " "):String {
	var size = text.codePointCount();
	if (size >= width)
		return text;
	var before = (width - size) >> 1;
	return text.padStart(size + before, fill).padEnd(width, fill);
}

/** `value` with `separator` between each group of three digits: `grouped(1234567)` is `"1,234,567"`. */
function grouped(value:Int, separator:String = ","):String {
	var written = '$value', digits = written.removePrefix("-");
	var builder = new StringBuilder(), first = digits.codePointCount() % 3, index = 0;
	if (digits != written)
		builder.append("-");
	for (digit in digits.codePoints()) {
		if (index > 0 && (index - first) % 3 == 0)
			builder.append(separator);
		builder.appendChar(digit);
		index++;
	}
	return builder.toString();
}

/**
 * `value` in hexadecimal, lowercase, with at least `digits` digits (zeros before), its 32 bits as an unsigned number: `-1`
 * is `"ffffffff"`.
 */
function hex(value:Int, digits:Int = 1):String {
	var count = 1;
	while (count < 8 && value >>> (count * 4) != 0)
		count++;
	var builder = new StringBuilder();
	for (position in 0...count) {
		var digit = (value >>> ((count - 1 - position) * 4)) & 15;
		builder.appendChar(digit < 10 ? "0".code + digit : "a".code + digit - 10);
	}
	return builder.toString().padStart(digits, "0");
}

package std.text;

import std.math.Constants;
/*
 * Numbers read from text and written as text, called as `Numbers.parseInt("42")` after `import std.text.Numbers;`. A
 * parse is strict: the whole text is the number, with no space around it, or the `Err` says why (`ParseError`). Haxe's
 * `Std.parseInt` and `Std.parseFloat`, which read the number a text starts with, are the lenient forms.
 */

/**
 * The `Int` that `text` is, in base `radix` (2 to 36, digits then letters of either case): an optional `+` or `-`, then
 * one digit or more. `OutOfRange` beyond the 32-bit range.
 */
function parseInt(text:String, radix:Int = 10):Result<Int, ParseError> {
	if (radix < 2 || radix > 36)
		throw new Exception('std.text.Numbers.parseInt: radix $radix is not from 2 to 36');
	if (text.isEmpty())
		return Err(Empty);
	var cursor = new TextCursor(text), negative = cursor.skip("-".code);
	if (!negative)
		cursor.skip("+".code);
	if (cursor.atEnd())
		return Err(Invalid(cursor.index()));
	// Accumulated as a Float, which holds every value up to 2^53 exactly, so the range is checked after each digit.
	var value = 0.0, limit = negative ? 2147483648.0 : 2147483647.0;
	while (!cursor.atEnd()) {
		var at = cursor.index(), digit = digitValue(cursor.advance());
		if (digit >= radix)
			return Err(Invalid(at));
		value = value * radix + digit;
		if (value > limit)
			return Err(OutOfRange);
	}
	return Ok((negative ? -value : value).toInt());
}

/**
 * The `Int64` that `text` is, in base `radix` (2 to 36), read as `parseInt` reads an `Int`. `OutOfRange` beyond the 64-bit
 * range.
 */
function parseInt64(text:String, radix:Int = 10):Result<Int64, ParseError> {
	if (radix < 2 || radix > 36)
		throw new Exception('std.text.Numbers.parseInt64: radix $radix is not from 2 to 36');
	if (text.isEmpty())
		return Err(Empty);
	var cursor = new TextCursor(text), negative = cursor.skip("-".code);
	if (!negative)
		cursor.skip("+".code);
	if (cursor.atEnd())
		return Err(Invalid(cursor.index()));
	// Accumulated below zero, where the range reaches one further, so the minimum parses; checked before each step.
	var limit:Int64 = negative ? haxe.Int64.make(0x80000000, 0) : -haxe.Int64.make(0x7FFFFFFF, -1);
	var before = haxe.Int64.div(limit, radix), value:Int64 = 0;
	while (!cursor.atEnd()) {
		var at = cursor.index(), digit = digitValue(cursor.advance());
		if (digit >= radix)
			return Err(Invalid(at));
		if (value < before)
			return Err(OutOfRange);
		value = value * radix;
		if (value < limit + digit)
			return Err(OutOfRange);
		value = value - digit;
	}
	return Ok(negative ? value : -value);
}

/**
 * The `Float` that `text` is: an optional sign, then digits with an optional `.` and fraction (`1.5`, `.5`, `2.`) and an
 * optional exponent (`1e-3`), or `inf`, `infinity` or `nan` in any case. `OutOfRange` when the value is too large to be
 * finite.
 */
function parseFloat(text:String):Result<Float, ParseError> {
	if (text.isEmpty())
		return Err(Empty);
	var cursor = new TextCursor(text);
	if (!cursor.skip("+".code))
		cursor.skip("-".code);
	var word = text.slice(cursor.index()).toLowerCase();
	if (word == "inf" || word == "infinity")
		return Ok(text.startsWith("-") ? Constants.NEGATIVE_INFINITY : Constants.POSITIVE_INFINITY);
	if (word == "nan")
		return Ok(Constants.NaN);
	var digits = countDigits(cursor);
	if (cursor.skip(".".code))
		digits += countDigits(cursor);
	if (digits == 0)
		return Err(Invalid(failure(text, cursor)));
	if (cursor.skip("e".code) || cursor.skip("E".code)) {
		if (!cursor.skip("+".code))
			cursor.skip("-".code);
		if (countDigits(cursor) == 0)
			return Err(Invalid(failure(text, cursor)));
	}
	if (!cursor.atEnd())
		return Err(Invalid(cursor.index()));
	var value = runtime.NumberText.parseFloat(text);
	return value.isFinite() ? Ok(value) : Err(OutOfRange);
}

/**
 * `value` with exactly `digits` digits after the point (0 to 20), rounded to the nearest, halves away from zero, as the
 * binary value is: `fixed(2.5, 0)` is `"3"`, `fixed(1.005, 2)` is `"1.00"`, since 1.005 is stored a little below it. A
 * value that is not finite, or of 1e21 or more, is written as interpolation writes it.
 */
function fixed(value:Float, digits:Int):String {
	if (digits < 0 || digits > 20)
		throw new Exception('std.text.Numbers.fixed: $digits digits is not from 0 to 20');
	if (!value.isFinite() || value.abs() >= 1e21)
		return '$value';
	var scale = 10.0.pow(digits), scaled = (value.abs() * scale + 0.5).floor();
	var whole = (scaled / scale).floor(), fraction = scaled - whole * scale;
	var text = wholeDigits(whole);
	if (digits > 0) {
		var tail = wholeDigits(fraction);
		text += "." + tail.padStart(digits, "0");
	}
	return value < 0 && scaled > 0 ? "-" + text : text;
}

/** The decimal digits of the whole, non-negative `value`, below 1e21. */
internal function wholeDigits(value:Float):String {
	if (value < 1)
		return "0";
	var digits = new StringBuilder(), reversed:Array<Int> = [];
	while (value >= 1) {
		var next = (value / 10).floor();
		reversed.push((value - next * 10).toInt());
		value = next;
	}
	var index = reversed.length;
	while (index-- > 0)
		digits.appendChar("0".code + reversed[index]);
	return digits.toString();
}

/** How many decimal digits the cursor moves past. */
internal function countDigits(cursor:TextCursor):Int {
	var count = 0;
	while (isDigit(cursor.peek())) {
		cursor.advance();
		count++;
	}
	return count;
}

/** Where a number that stopped at the cursor failed: there, or its last character when the text ran out. */
internal function failure(text:String, cursor:TextCursor):TextIndex
	return cursor.atEnd() ? text.indexBefore(text.endIndex()) : cursor.index();

internal function isDigit(code:Int):Bool
	return code >= "0".code && code <= "9".code;

/** The value of the digit or letter `code` as a digit (`a` and `A` are 10), or 36 when it is neither. */
internal function digitValue(code:Int):Int
	return code >= "0".code && code <= "9".code ? code - "0".code : code >= "a".code
		&& code <= "z".code ? code - "a".code
		+ 10 : code >= "A".code && code <= "Z".code ? code - "A".code + 10 : 36;

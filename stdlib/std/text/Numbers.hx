package std.text;

import haxe.Int64;
import runtime.FloatBits;
import std.math.Constants;
import std.text.Storage;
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
		throw new Exception('the radix $radix is not from 2 to 36');
	if (text.isEmpty())
		return Err(Empty);
	var end = Storage.end(text), negative = codeAt(text, 0, end) == "-".code, offset = afterSign(text, 0, end);
	if (offset >= end)
		return Err(Invalid(new TextIndex(offset)));
	// Accumulated as a Float, which holds every value up to 2^53 exactly, so the range is checked after each digit.
	var value = 0.0, limit = negative ? 2147483648.0 : 2147483647.0;
	while (offset < end) {
		var at = offset, code = Storage.codePointAt(text, offset), digit = digitValue(code);
		offset += Storage.width(code);
		if (digit >= radix)
			return Err(Invalid(new TextIndex(at)));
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
	var end = Storage.end(text), negative = codeAt(text, 0, end) == "-".code, offset = afterSign(text, 0, end);
	if (offset >= end)
		return Err(Invalid(new TextIndex(offset)));
	// Accumulated below zero, where the range reaches one further, so the minimum parses; checked before each step.
	var limit:Int64 = negative ? haxe.Int64.make(0x80000000, 0) : -haxe.Int64.make(0x7FFFFFFF, -1);
	var before = haxe.Int64.div(limit, radix), value:Int64 = 0;
	while (offset < end) {
		var at = offset, code = Storage.codePointAt(text, offset), digit = digitValue(code);
		offset += Storage.width(code);
		if (digit >= radix)
			return Err(Invalid(new TextIndex(at)));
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
	var end = Storage.end(text), offset = afterSign(text, 0, end);
	if (isWordAt(text, offset, end, "inf") || isWordAt(text, offset, end, "infinity"))
		return Ok(codeAt(text, 0, end) == "-".code ? Constants.NEGATIVE_INFINITY : Constants.POSITIVE_INFINITY);
	if (isWordAt(text, offset, end, "nan"))
		return Ok(Constants.NaN);
	// A digit is one unit wide, so the units a run of them spans count them.
	var start = offset;
	offset = skipDigits(text, offset, end);
	var digits = offset - start;
	if (codeAt(text, offset, end) == ".".code) {
		start = offset + 1;
		offset = skipDigits(text, start, end);
		digits += offset - start;
	}
	if (digits == 0)
		return Err(Invalid(failure(text, offset, end)));
	var exponent = codeAt(text, offset, end);
	if (exponent == "e".code || exponent == "E".code) {
		start = afterSign(text, offset + 1, end);
		offset = skipDigits(text, start, end);
		if (offset == start)
			return Err(Invalid(failure(text, offset, end)));
	}
	if (offset < end)
		return Err(Invalid(new TextIndex(offset)));
	var value = runtime.NumberText.parseFloat(text);
	return value.isFinite() ? Ok(value) : Err(OutOfRange);
}

/**
 * `value` with exactly `digits` digits after the point (0 to 20), rounded to the nearest, halves away from zero, as the
 * binary value is: `fixed(2.5, 0)` is `"3"`, `fixed(1.005, 2)` is `"1.00"`, since 1.005 is stored a little below it, and
 * `fixed(0.1, 20)` is `"0.10000000000000000555"`. A value that rounds to zero has no sign. A value that is not finite, or
 * of 1e21 or more, is written as interpolation writes it.
 */
function fixed(value:Float, digits:Int):String {
	if (digits < 0 || digits > 20)
		throw new Exception('$digits digits after the point is not from 0 to 20');
	if (!value.isFinite() || value.abs() >= 1e21)
		return '$value';
	// The value is mantissa * 2^exponent exactly, with mantissa below 2^53 and, below 1e21, exponent at most 17.
	var bits = FloatBits.toInt64(value);
	var exponent = Int64.toInt(bits >>> 52) & 0x7ff;
	var mantissa = bits & Int64.make(0xfffff, 0xffffffff);
	if (exponent == 0)
		exponent = 1;
	else
		mantissa = mantissa | Int64.make(0x100000, 0);
	exponent -= 1075;
	// The whole part in base-10^9 words, `low` last. A shift operator takes its count modulo 64, hence the guards.
	var whole = exponent >= 0 ? mantissa : exponent > -64 ? mantissa >>> -exponent : Int64.ofInt(0);
	var low = Int64.toInt(Int64.mod(whole, BILLION)), middle = Int64.toInt(Int64.div(whole, BILLION)), high = 0;
	if (exponent > 0) {
		var product = Int64.ofInt(low) << exponent;
		low = Int64.toInt(Int64.mod(product, BILLION));
		product = (Int64.ofInt(middle) << exponent) + Int64.div(product, BILLION);
		middle = Int64.toInt(Int64.mod(product, BILLION));
		high = Int64.toInt(Int64.div(product, BILLION));
	}
	// The fraction, exactly, as a 128-bit binary fraction in four 32-bit words, `word3` first. One that needs more than
	// 128 bits is below 2^-75, under half the twentieth decimal: it rounds to zero, as these zero words do.
	var word0 = Int64.ofInt(0), word1 = Int64.ofInt(0), word2 = Int64.ofInt(0), word3 = Int64.ofInt(0);
	if (exponent < 0 && exponent >= -128) {
		var fraction = exponent > -64 ? mantissa & ((Int64.ofInt(1) << -exponent) - 1) : mantissa,
			offset = 128 + exponent;
		word0 = fractionWord(fraction, offset);
		word1 = fractionWord(fraction, offset - 32);
		word2 = fractionWord(fraction, offset - 64);
		word3 = fractionWord(fraction, offset - 96);
	}
	// Each decimal is the fraction times ten, past its top; the first ten go to `head`, the rest to `tail`.
	var head = Int64.ofInt(0),
		tail = Int64.ofInt(0),
		headCount = digits < 10 ? digits : 10,
		tailCount = digits - headCount;
	for (position in 0...digits) {
		word0 = word0 * 10;
		word1 = word1 * 10 + (word0 >>> 32);
		word2 = word2 * 10 + (word1 >>> 32);
		word3 = word3 * 10 + (word2 >>> 32);
		var decimal = word3 >>> 32;
		word0 = word0 & WORD;
		word1 = word1 & WORD;
		word2 = word2 & WORD;
		word3 = word3 & WORD;
		if (position < 10)
			head = head * 10 + decimal;
		else
			tail = tail * 10 + decimal;
	}
	// What is left is at least a half exactly when its top bit is set; a half rounds up, away from zero.
	var up = Int64.toInt(word3 >>> 31) != 0;
	if (up && tailCount > 0) {
		tail = tail + 1;
		up = tail == powerOfTen(tailCount);
		if (up)
			tail = 0;
	}
	if (up && headCount > 0) {
		head = head + 1;
		up = head == powerOfTen(headCount);
		if (up)
			head = 0;
	}
	if (up && ++low == BILLION_INT) {
		low = 0;
		if (++middle == BILLION_INT) {
			middle = 0;
			high++;
		}
	}
	var text = new StringBuilder();
	if (value < 0 && (low != 0 || middle != 0 || high != 0 || head != 0 || tail != 0))
		text.appendChar("-".code);
	if (high != 0) {
		appendDigits(text, high, 1);
		appendDigits(text, middle, 9);
		appendDigits(text, low, 9);
	} else if (middle != 0) {
		appendDigits(text, middle, 1);
		appendDigits(text, low, 9);
	} else {
		appendDigits(text, low, 1);
	}
	if (digits > 0) {
		text.appendChar(".".code);
		appendDigits(text, head, headCount);
		if (tailCount > 0)
			appendDigits(text, tail, tailCount);
	}
	return text.toString();
}

internal final BILLION_INT = 1000000000;
internal final BILLION = Int64.ofInt(1000000000);
internal final WORD = Int64.make(0, 0xffffffff);

/** Bits 0 to 31 of `fraction` times 2^`shift`, a shift that may be negative or past 64. */
internal function fractionWord(fraction:Int64, shift:Int):Int64 {
	var shifted = shift >= 0
		? (shift < 64 ? fraction << shift : Int64.ofInt(0)) : (shift > -64 ? fraction >>> -shift : Int64.ofInt(0));
	return shifted & WORD;
}

/** 10^`count`. */
internal function powerOfTen(count:Int):Int64 {
	var power = Int64.ofInt(1);
	for (_ in 0...count)
		power = power * 10;
	return power;
}

/** The decimal digits of the non-negative `value`, padded with zeros to `width` of them. */
internal function appendDigits(text:StringBuilder, value:Int64, width:Int):Void {
	var count = 1, place = Int64.ofInt(1);
	while (Int64.compare(Int64.div(value, place), Int64.ofInt(10)) >= 0) {
		place = place * 10;
		count++;
	}
	while (count < width) {
		text.appendChar("0".code);
		width--;
	}
	while (count-- > 0) {
		text.appendChar("0".code + Int64.toInt(Int64.div(value, place)));
		value = Int64.mod(value, place);
		place = Int64.div(place, Int64.ofInt(10));
	}
}

/*
 * The parses read their text by offset (`Storage`), not with a `TextCursor`: a number's grammar is ASCII, and a parse
 * that makes no cursor allocates nothing.
 */

/** The code point at `offset` in `text`, whose end is `end`, or -1 at the end. */
internal inline function codeAt(text:String, offset:Int, end:Int):Int
	return offset < end ? Storage.codePointAt(text, offset) : -1;

/** The offset past the `+` or `-` at `offset`, or `offset` when there is neither. */
internal function afterSign(text:String, offset:Int, end:Int):Int {
	var code = codeAt(text, offset, end);
	return code == "+".code || code == "-".code ? offset + 1 : offset;
}

/** The offset past the decimal digits from `offset`. */
internal function skipDigits(text:String, offset:Int, end:Int):Int {
	while (isDigit(codeAt(text, offset, end)))
		offset++;
	return offset;
}

/** Whether the text from `offset` to its end is `word`, lowercase ASCII letters, in any case. */
internal function isWordAt(text:String, offset:Int, end:Int, word:String):Bool {
	var length = Storage.end(word);
	if (end - offset != length)
		return false;
	// Setting bit 5 lowercases an ASCII letter and leaves every other code point unequal to one.
	for (index in 0...length)
		if ((Storage.codePointAt(text, offset + index) | 0x20) != Storage.codePointAt(word, index))
			return false;
	return true;
}

/** Where a number that stopped at `offset` failed: there, or its last character when the text ran out. */
internal function failure(text:String, offset:Int, end:Int):TextIndex
	return offset >= end ? text.indexBefore(text.endIndex()) : new TextIndex(offset);

internal function isDigit(code:Int):Bool
	return code >= "0".code && code <= "9".code;

/** The value of the digit or letter `code` as a digit (`a` and `A` are 10), or 36 when it is neither. */
internal function digitValue(code:Int):Int
	return code >= "0".code && code <= "9".code ? code - "0".code : code >= "a".code
		&& code <= "z".code ? code - "a".code
		+ 10 : code >= "A".code && code <= "Z".code ? code - "A".code + 10 : 36;

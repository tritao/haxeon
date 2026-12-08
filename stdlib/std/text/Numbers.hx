package std.text;

import haxe.Int64;
import runtime.FloatBits;
/*
 * Numbers written as text, called as `Numbers.fixed(2.5, 1)` after `import std.text.Numbers;`. Reading one is its type's:
 * `Int.parse`, `Int64.parse` and `Float.parse` (ADR 0007 section 26).
 */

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

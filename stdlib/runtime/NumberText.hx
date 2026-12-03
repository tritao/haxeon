package runtime;

/*
 * Text to numbers as the runtime reads them, for `std.text.Numbers` and the compatibility package's `Std`.
 */

import std.math.Constants;

#if !wasm
/**
 * The number `value` starts with, after leading whitespace, as C's `strtod` reads it (`"2.5px"` gives 2.5), or NaN when
 * it does not start with one.
 */
@:hlNative("haxeon_runtime", "__std_parse_float")
extern function parseFloat(value:String):Float;
#else
/**
 * The number `value` starts with, after leading whitespace, as C's `strtod` reads it (`"2.5px"` gives 2.5), or NaN when
 * it does not start with one. Wasm parses it in Haxe, correctly rounded as `strtod` is.
 */
function parseFloat(value:String):Float {
	if (value == null)
		return Constants.NaN;
	var position = skipSpace(value, 0), negative = false;
	if (position < value.length && (value.charCodeAt(position) == "+".code || value.charCodeAt(position) == "-".code))
		negative = value.charCodeAt(position++) == "-".code;
	var rest = value.substr(position).toLowerCase();
	if (rest.startsWith("inf"))
		return negative ? Constants.NEGATIVE_INFINITY : Constants.POSITIVE_INFINITY;
	if (rest.startsWith("nan"))
		return Constants.NaN;
	// Digits past the kept ones only matter as nonzero or not: one sticky digit stands for them.
	var digits:Array<Int> = [], exponent = 0, seen = 0, truncated = false;
	while (position < value.length && digitValue(value.charCodeAt(position)) < 10) {
		var digit = digitValue(value.charCodeAt(position++));
		seen++;
		if (digits.length < DecimalToFloat.MAX_DIGITS) {
			if (digit != 0 || digits.length > 0)
				digits.push(digit);
		} else {
			exponent++;
			truncated = truncated || digit != 0;
		}
	}
	if (position < value.length && value.charCodeAt(position) == ".".code) {
		position++;
		while (position < value.length && digitValue(value.charCodeAt(position)) < 10) {
			var digit = digitValue(value.charCodeAt(position++));
			seen++;
			if (digits.length < DecimalToFloat.MAX_DIGITS) {
				if (digit != 0 || digits.length > 0)
					digits.push(digit);
				exponent--;
			} else
				truncated = truncated || digit != 0;
		}
	}
	if (seen == 0)
		return Constants.NaN;
	if (truncated) {
		digits.push(1);
		exponent--;
	}
	if (position < value.length && (value.charCodeAt(position) == "e".code || value.charCodeAt(position) == "E".code)) {
		var cursor = position + 1, exponentNegative = false, exponentValue = 0, exponentDigits = 0;
		if (cursor < value.length && (value.charCodeAt(cursor) == "+".code || value.charCodeAt(cursor) == "-".code))
			exponentNegative = value.charCodeAt(cursor++) == "-".code;
		while (cursor < value.length && digitValue(value.charCodeAt(cursor)) < 10) {
			if (exponentValue < 100000)
				exponentValue = exponentValue * 10 + digitValue(value.charCodeAt(cursor));
			cursor++;
			exponentDigits++;
		}
		if (exponentDigits > 0)
			exponent += exponentNegative ? -exponentValue : exponentValue;
	}
	var result = DecimalToFloat.nearest(digits, exponent);
	return negative ? -result : result;
}

#end

/**
 * The integer `value` starts with, as Haxe's `Std.parseInt` reads it on every target: leading whitespace, an optional
 * sign, then "0x" and hexadecimal digits or decimal digits, up to the first character that is not one; null when there are no digits. A leading 0 does not make it octal.
 */
function parseIntPrefix(value:Null<String>):Null<Int> {
	if (value == null)
		return null;
	var position = skipSpace(value, 0), negative = false;
	if (position < value.length && (value.charCodeAt(position) == "+".code || value.charCodeAt(position) == "-".code))
		negative = value.charCodeAt(position++) == "-".code;
	var base = 10;
	if (position + 2 < value.length && value.charCodeAt(position) == "0".code
		&& (value.charCodeAt(position + 1) == "x".code || value.charCodeAt(position + 1) == "X".code)
		&& digitValue(value.charCodeAt(position + 2)) < 16) {
		base = 16;
		position += 2;
	}
	var start = position, result = 0;
	while (position < value.length) {
		var digit = digitValue(value.charCodeAt(position));
		if (digit >= base)
			break;
		result = result * base + digit;
		position++;
	}
	if (position == start)
		return null;
	return negative ? -result : result;
}

internal function skipSpace(value:String, position:Int):Int {
	while (position < value.length) {
		var code = value.charCodeAt(position);
		if (code != 32 && (code < 9 || code > 13))
			break;
		position++;
	}
	return position;
}

internal function digitValue(code:Int):Int
	return code >= "0".code && code <= "9".code ? code - "0".code : code >= "a".code
		&& code <= "z".code ? code - "a".code + 10 : code >= "A".code
		&& code <= "Z".code ? code - "A".code + 10 : 99;

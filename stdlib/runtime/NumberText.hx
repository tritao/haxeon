package runtime;

#if wasm
import runtime.FloatText;
#end

/*
 * Text to numbers as the runtime reads them, for `std.text.Numbers` and the compatibility package's `Std`.
 */

#if !wasm
/**
 * The number `value` starts with, after leading whitespace, rounded correctly to the nearest double (`"2.5px"` gives 2.5),
 * or NaN when it does not start with one: [sign] (digits [. digits] | . digits) [e [sign] digits], or `inf`, `infinity`
 * or `nan` in any case. HashLink's runtime reads it in C (float_text.c), Wasm in Haxe (`runtime.FloatText`).
 */
@:hlNative("haxeon_runtime", "__std_parse_float")
extern function parseFloat(value:String):Float;
#else
/**
 * The number `value` starts with, after leading whitespace, rounded correctly to the nearest double (`"2.5px"` gives 2.5),
 * or NaN when it does not start with one; `runtime.FloatText.parse` describes the forms read.
 */
inline function parseFloat(value:String):Float
	return FloatText.parse(value);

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

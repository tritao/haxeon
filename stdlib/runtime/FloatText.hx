package runtime;

#if !wasm
#error "runtime.FloatText is the Wasm backends' float text; HashLink's runtime has it in C (float_text.c)"
#end

import runtime.FloatBits;
import runtime.FloatTextTableData;
import runtime.RuntimeData;

/*
 * Float text by unrounded scaling (https://research.swtch.com/fp): the shortest digits that read back as the same double,
 * and decimal text rounded correctly to the nearest double. HashLink's runtime does the same in C,
 * vendor/hashlink/src/std/float_text.c, ported like this from rsc/fpfmt (BSD-3-Clause, The Go Authors); the two are kept
 * in step, and their tables come from scripts/generate-float-text-tables.py.
 *
 * Formatting allocates only the string it returns. Parsing allocates nothing, except for a number of more than 19
 * significant digits whose first 19 leave it beside a halfway point between two doubles: that is decided exactly, in big
 * integers.
 */

@:hlNative("haxeon_runtime", "__string_byte_at")
internal extern function byteAt(text:String, offset:Int):Int;

@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function byteLength(text:String):Int;

/**
 * `value` as Haxe prints a Float: the shortest digits that read back as it, in fixed notation when the decimal point falls
 * within 21 digits left and 6 right of them, else in scientific notation; `NaN`, `Infinity`, `-Infinity`, and `0` for
 * either zero.
 */
function format(value:Float):String {
	if (value != value)
		return "NaN";
	if (value == 0)
		return "0";
	var bits = FloatBits.toInt64(value), negative = bits < 0;
	var field = (bits >>> 52).toInt() & 0x7FF;
	if (field == 0x7FF)
		return negative ? "-Infinity" : "Infinity";
	// value = m * 2^e with m left-justified to 64 bits.
	var m = (bits & 0xFFFFFFFFFFFFF) << 11;
	if (field == 0) {
		var shift = 64 - bitLength(m);
		return shortest(negative, m << shift, -1085 - shift);
	}
	return shortest(negative, m | 0x8000000000000000, field - 1 - 1085);
}

/**
 * The number `text` starts with after leading whitespace: [sign] (digits [. digits] | . digits) [e [sign] digits], or
 * `inf`, `infinity` or `nan` in any case, rounded to the nearest double, ties to even; NaN when there is none.
 */
function parse(text:String):Float {
	if (text == null)
		return Float.NaN;
	var length = byteLength(text), position = 0;
	while (position < length) {
		var code = byteAt(text, position);
		if (code != 32 && (code < 9 || code > 13))
			break;
		position++;
	}
	var negative = false;
	if (position < length && (byteAt(text, position) == "+".code || byteAt(text, position) == "-".code))
		negative = byteAt(text, position++) == "-".code;
	if (hasWord(text, length, position, "inf"))
		return negative ? Float.NEGATIVE_INFINITY : Float.POSITIVE_INFINITY;
	if (hasWord(text, length, position, "nan"))
		return Float.NaN;
	// The first 19 significant digits go to d; `cut` says a later one is nonzero.
	var start = position, d:Int64 = 0, count = 0, seen = 0, exponent = 0, cut = false;
	while (position < length && isDigit(byteAt(text, position))) {
		var digit = byteAt(text, position++) - "0".code;
		seen++;
		if (count == 0 && digit == 0)
			continue;
		if (count < 19)
			d = d * 10 + digit;
		else {
			exponent++;
			cut = cut || digit != 0;
		}
		count++;
	}
	if (position < length && byteAt(text, position) == ".".code) {
		position++;
		while (position < length && isDigit(byteAt(text, position))) {
			var digit = byteAt(text, position++) - "0".code;
			seen++;
			if (count == 0 && digit == 0) {
				exponent--;
				continue;
			}
			if (count < 19) {
				d = d * 10 + digit;
				exponent--;
			} else
				cut = cut || digit != 0;
			count++;
		}
	}
	if (seen == 0)
		return Float.NaN;
	var end = position;
	if (position < length && (byteAt(text, position) == "e".code || byteAt(text, position) == "E".code)) {
		var cursor = position + 1, exponentNegative = false, value = 0, exponentDigits = 0;
		if (cursor < length && (byteAt(text, cursor) == "+".code || byteAt(text, cursor) == "-".code))
			exponentNegative = byteAt(text, cursor++) == "-".code;
		while (cursor < length && isDigit(byteAt(text, cursor))) {
			if (value < 100000)
				value = value * 10 + byteAt(text, cursor) - "0".code;
			cursor++;
			exponentDigits++;
		}
		if (exponentDigits > 0)
			exponent += exponentNegative ? -value : value;
	}
	if (count == 0)
		return negative ? -0.0 : 0.0;
	var result:Float;
	if ((count < 19 ? count : 19) - 1 + exponent >= 309)
		result = Float.POSITIVE_INFINITY;
	else {
		result = parseScaled(d, exponent);
		// A nonzero digit past the 19th puts the value strictly between d and d + 1; when those round apart, decide exactly.
		if (cut && parseScaled(d + 1, exponent) != result)
			result = parseExact(text, start, end, count, exponent, result);
	}
	return negative ? -result : result;
}

/** The shortest decimal that reads back as m * 2^e, m left-justified, as `layout` writes it. */
internal function shortest(negative:Bool, m:Int64, e:Int):String {
	var one:Int64 = 1, z = 11, p:Int, min:Int64;
	if (m == 0x8000000000000000 && e > -1085) {
		// A power of two: the gap below is half the gap above.
		p = -(((e + z) * 631305 - 261663) >> 21);
		min = m - (one << (z - 2));
	} else {
		if (e < -1085)
			z = 11 + (-1085 - e);
		p = -log10Pow2(e + z);
		min = m - (one << (z - 1));
	}
	var max = m + (one << (z - 1)), odd = (m >>> z).toInt() & 1, s = -(e + log2Pow10(p) + 3);
	var low = ceil(uscale(min, p, s) + odd), high = floor(uscale(max, p, s) - odd);
	var d = high / 10;
	if (!unsignedLess(d * 10, low)) {
		var exponent = -(p - 1);
		while (d % 10 == 0) {
			d = d / 10;
			exponent++;
		}
		return layout(negative, d, exponent);
	}
	d = low;
	if (unsignedLess(d, high))
		d = roundHalfEven(uscale(m, p, s));
	return layout(negative, d, -p);
}

/** negative ? -d * 10^exponent : d * 10^exponent, d at most 17 digits with no trailing zero, as `format` describes. */
internal function layout(negative:Bool, d:Int64, exponent:Int):String {
	var count = 1, power:Int64 = 10;
	while (count < 17 && !unsignedLess(d, power)) {
		power = power * 10;
		count++;
	}
	var point = count + exponent, sign = negative ? 1 : 0, scientific = point > 21 || point <= -6;
	var written = point - 1, magnitude = written < 0 ? -written : written;
	var length = sign + (scientific
		? count + (count > 1 ? 1 : 0) + 2 + (magnitude >= 100 ? 3 : magnitude >= 10 ? 2 : 1) : point <= 0 ? 2
		- point + count : (count > point ? count + 1 : point));
	var text = RuntimeData.asciiString(length);
	if (negative)
		RuntimeData.setAscii(text, 0, "-".code);
	// d below 10^17 splits into two Ints of at most 9 digits, so each digit takes Int arithmetic.
	var upper = (d / 1000000000).toInt(), lower = (d % 1000000000).toInt();
	var index = count;
	while (index-- > 0) {
		var digit = lower % 10;
		lower = Std.int(lower / 10);
		if (count - index == 9)
			lower = upper;
		var at = scientific ? sign + (index == 0 ? 0 : index + 1) : point <= 0 ? sign + 2 - point + index : sign
			+ (index < point ? index : index + 1);
		RuntimeData.setAscii(text, at, "0".code + digit);
	}
	if (scientific) {
		var at = sign + 1;
		if (count > 1) {
			RuntimeData.setAscii(text, at, ".".code);
			at += count;
		}
		RuntimeData.setAscii(text, at++, "e".code);
		RuntimeData.setAscii(text, at++, written < 0 ? "-".code : "+".code);
		if (magnitude >= 100)
			RuntimeData.setAscii(text, at++, "0".code + Std.int(magnitude / 100));
		if (magnitude >= 10)
			RuntimeData.setAscii(text, at++, "0".code + Std.int(magnitude / 10) % 10);
		RuntimeData.setAscii(text, at, "0".code + magnitude % 10);
	} else if (point <= 0) {
		RuntimeData.setAscii(text, sign, "0".code);
		RuntimeData.setAscii(text, sign + 1, ".".code);
		for (zero in 0...- point)
			RuntimeData.setAscii(text, sign + 2 + zero, "0".code);
	} else if (point < count)
		RuntimeData.setAscii(text, sign + point, ".".code);
	else
		for (zero in count...point)
			RuntimeData.setAscii(text, sign + zero, "0".code);
	return text;
}

/** d * 10^p rounded to the nearest double; d is nonzero. */
internal function parseScaled(d:Int64, p:Int):Float {
	if (p < FloatTextTableData.MIN_EXPONENT)
		return 0.0;
	if (p > FloatTextTableData.MAX_EXPONENT)
		return Float.POSITIVE_INFINITY;
	var one:Int64 = 1, b = bitLength(d), lp = log2Pow10(p), e = 53 - b - lp;
	if (e > 1074)
		e = 1074;
	var u = uscale(d << (64 - b), p, -(e - (64 - b) + lp + 3));
	if (!unsignedLess(u, (one << 55) - 2)) {
		u = (u >>> 1) | (u & one);
		e--;
	}
	var m = roundHalfEven(u), hidden = one << 52;
	if ((m & hidden) == 0)
		return FloatBits.fromInt64(m);
	var biased = 1075 - e;
	if (biased >= 2047)
		return Float.POSITIVE_INFINITY;
	return FloatBits.fromInt64((m - hidden) | ((biased:Int64) << 52));
}

/** Digits past this many only matter as a sticky bit: a halfway point between doubles has fewer significant digits. */
internal inline final EXACT_DIGITS = 800;

/**
 * Between the adjacent doubles `low` and its successor, the one nearest the digits of `text` from `start` to `end` (count
 * significant ones, the first 19 scaled by 10^exponent), by comparing them exactly with the halfway point between the two.
 */
internal function parseExact(text:String, start:Int, end:Int, count:Int, exponent:Int, low:Float):Float {
	var decimal = [0], taken = 0, more = false;
	for (position in start...end) {
		var code = byteAt(text, position);
		if (code == ".".code || taken == 0 && code == "0".code)
			continue;
		if (taken < EXACT_DIGITS) {
			multiplyAdd(decimal, 10, code - "0".code);
			taken++;
		} else
			more = more || code != "0".code;
	}
	var scale = exponent + 19 - taken;
	var bits = FloatBits.toInt64(low), field = (bits >>> 52).toInt();
	var m = bits & 0xFFFFFFFFFFFFF, e = -1074;
	if (field != 0) {
		m = m | 0x10000000000000;
		e = field - 1075;
	}
	m = m * 2 + 1;
	var halfway = [for (shift in [0, 16, 32, 48])(m >>> shift).toInt() & 0xFFFF];
	// decimal * 10^scale against halfway * 2^(e - 1), each side's powers moved to where they are positive.
	var twoDecimal = 0, twoHalfway = 0;
	if (scale >= 0) {
		multiplyPowerOfFive(decimal, scale);
		twoDecimal += scale;
	} else {
		multiplyPowerOfFive(halfway, -scale);
		twoHalfway -= scale;
	}
	if (e - 1 >= 0)
		twoHalfway += e - 1;
	else
		twoDecimal += 1 - e;
	var common = twoDecimal < twoHalfway ? twoDecimal : twoHalfway;
	shiftLeft(decimal, twoDecimal - common);
	shiftLeft(halfway, twoHalfway - common);
	var order = compare(decimal, halfway);
	if (order < 0 || order == 0 && !more && (bits.toInt() & 1) == 0)
		return low;
	return FloatBits.fromInt64(bits + 1);
}

/** unround(x * 2^e * 10^p) for left-justified x, where s = -(e + log2Pow10(p) + 3): the value over 4, with a sticky bit. */
internal function uscale(x:Int64, p:Int, s:Int):Int64 {
	var entry = FloatTextTableData.address() + (p - FloatTextTableData.MIN_EXPONENT) * 16;
	var low = word(entry), high = word(entry + 8), one:Int64 = 1, zero:Int64 = 0;
	var hi = multiplyHigh(x, high), mid = x * high, sticky = one;
	if ((hi & ((one << (s & 63)) - one)) == zero) {
		var mid2 = multiplyHigh(x, low);
		sticky = unsignedLess(one, mid - mid2) ? one : zero;
		if (unsignedLess(mid, mid2))
			hi = hi - one;
	}
	return (s < 64 ? hi >>> s : zero) | sticky;
}

internal inline function word(address:Int):Int64 {
	var low:UInt32 = cast RuntimeData.loadI32(address);
	return ((RuntimeData.loadI32(address + 4):Int64) << 32) | low;
}

/** Whether `left` is below `right`, both read as unsigned. */
internal inline function unsignedLess(left:Int64, right:Int64):Bool {
	var a:UInt64 = cast left, b:UInt64 = cast right;
	return a < b;
}

/** The high 64 bits of the unsigned 128-bit product of x and y. */
internal function multiplyHigh(x:Int64, y:Int64):Int64 {
	// 2^32 - 1, in decimal: a hexadecimal literal of up to 32 bits is an `Int`'s bits.
	var mask:Int64 = 4294967295;
	var x0 = x & mask, x1 = x >>> 32, y0 = y & mask, y1 = y >>> 32;
	var p00 = x0 * y0, p01 = x0 * y1, p10 = x1 * y0, p11 = x1 * y1;
	var middle = p10 + (p00 >>> 32) + (p01 & mask);
	return p11 + (middle >>> 32) + (p01 >>> 32);
}

internal function bitLength(x:Int64):Int {
	var high = (x >>> 32).toInt(), word = high != 0 ? high : x.toInt(), length = high != 0 ? 32 : 0;
	while (word != 0) {
		word >>>= 1;
		length++;
	}
	return length;
}

internal inline function floor(u:Int64):Int64
	return u >>> 2;

internal inline function ceil(u:Int64):Int64
	return (u + 3) >>> 2;

internal inline function roundHalfEven(u:Int64):Int64
	return (u + 1 + ((u >>> 2) & 1)) >>> 2;

/** floor(x * log10(2)) and floor(x * log2(10)) */
internal inline function log10Pow2(x:Int):Int
	return (x * 78913) >> 18;

internal inline function log2Pow10(x:Int):Int
	return (x * 108853) >> 15;

internal inline function isDigit(code:Int):Bool
	return code >= "0".code && code <= "9".code;

internal function hasWord(text:String, length:Int, at:Int, word:String):Bool {
	for (index in 0...word.length) {
		var code = at + index < length ? byteAt(text, at + index) : -1;
		if ((code >= "A".code && code <= "Z".code ? code + 32 : code) != word.charCodeAt(index))
			return false;
	}
	return true;
}

// Natural numbers as little-endian arrays of 16-bit limbs, for `parseExact`.

internal function multiplyAdd(value:Array<Int>, factor:Int, addend:Int):Void {
	var carry = addend;
	for (index in 0...value.length) {
		carry += value[index] * factor;
		value[index] = carry & 0xFFFF;
		carry >>>= 16;
	}
	if (carry != 0)
		value.push(carry);
}

internal function multiplyPowerOfFive(value:Array<Int>, power:Int):Void {
	while (power >= 6) {
		multiplyAdd(value, 15625, 0);
		power -= 6;
	}
	var factor = 1;
	while (power-- > 0)
		factor *= 5;
	if (factor > 1)
		multiplyAdd(value, factor, 0);
}

internal function shiftLeft(value:Array<Int>, shift:Int):Void {
	var bits = shift & 15;
	if (bits != 0) {
		var carry = 0;
		for (index in 0...value.length) {
			var shifted = (value[index] << bits) | carry;
			value[index] = shifted & 0xFFFF;
			carry = shifted >>> 16;
		}
		if (carry != 0)
			value.push(carry);
	}
	for (_ in 0...shift >> 4)
		value.unshift(0);
}

internal function compare(left:Array<Int>, right:Array<Int>):Int {
	var leftLength = significantLength(left), rightLength = significantLength(right);
	if (leftLength != rightLength)
		return leftLength < rightLength ? -1 : 1;
	var index = leftLength;
	while (index-- > 0)
		if (left[index] != right[index])
			return left[index] < right[index] ? -1 : 1;
	return 0;
}

internal function significantLength(value:Array<Int>):Int {
	var length = value.length;
	while (length > 0 && value[length - 1] == 0)
		length--;
	return length;
}

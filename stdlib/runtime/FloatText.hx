package runtime;

#if !wasm
#error "runtime.FloatText is the Wasm backends' float text; HashLink's runtime has it in C (float_text.c)"
#end

import runtime.FloatBits;
import runtime.FloatExact;
import runtime.FloatTextTableData;
import runtime.RuntimeData;

/*
 * Float text by unrounded scaling (https://research.swtch.com/fp): the shortest digits that read back as the same double,
 * and decimal text rounded correctly to the nearest double. HashLink's runtime does the same in C,
 * vendor/hashlink/src/std/float_text.c, ported like this from rsc/fpfmt (BSD-3-Clause, The Go Authors); the two are kept
 * in step, and their tables come from scripts/generate-float-text-tables.py.
 *
 * Formatting allocates only the string it returns. Parsing allocates nothing: a number of more than 19 significant digits whose
 * first 19 leave it beside a halfway point between two doubles is decided exactly, in big integers made once (`FloatExact`).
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
	var result = cutToDouble(d, count, exponent);
	// A nonzero digit past the 19th puts the value strictly between d and d + 1; when those round apart, decide exactly.
	if (cut && cutToDouble(d + 1, count, exponent) != result)
		result = parseExact(text, start, end, exponent, result);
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
		lower = Math.trunc(lower / 10);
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
			RuntimeData.setAscii(text, at++, "0".code + Math.trunc(magnitude / 100));
		if (magnitude >= 10)
			RuntimeData.setAscii(text, at++, "0".code + Math.trunc(magnitude / 10) % 10);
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

/** d * 10^exponent rounded to the nearest double, d the first 19 digits at most of `count`; infinity past the greatest one. */
@:noGc internal function cutToDouble(d:Int64, count:Int, exponent:Int):Float
	return (count < 19 ? count : 19) - 1 + exponent >= 309 ? Float.POSITIVE_INFINITY : parseScaled(d, exponent);

/** d * 10^p rounded to the nearest double; d is nonzero. */
@:noGc internal function parseScaled(d:Int64, p:Int):Float {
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

/**
 * Between the adjacent doubles `low` and its successor, the one nearest the digits of `text` from `start` to `end`, the first
 * 19 significant ones scaled by 10^exponent, by comparing them exactly with the halfway point between the two.
 */
internal function parseExact(text:String, start:Int, end:Int, exponent:Int, low:Float):Float {
	var taken = 0, more = false;
	FloatExact.begin();
	for (position in start...end) {
		var code = byteAt(text, position);
		if (code == ".".code || taken == 0 && code == "0".code)
			continue;
		if (taken < FloatExact.EXACT_DIGITS) {
			FloatExact.digit(code - "0".code);
			taken++;
		} else
			more = more || code != "0".code;
	}
	return FloatExact.nearest(exponent + 19 - taken, more, low);
}

/** unround(x * 2^e * 10^p) for left-justified x, where s = -(e + log2Pow10(p) + 3): the value over 4, with a sticky bit. */
@:noGc internal function uscale(x:Int64, p:Int, s:Int):Int64 {
	var q = 0, r = p - FloatTextTableData.BASE_EXPONENT;
	while (r >= FloatTextTableData.STEP) {
		r -= FloatTextTableData.STEP;
		q++;
	}
	var entry = FloatTextTableData.address() + q * FloatTextTableData.ENTRY_BYTES;
	var c0 = word(entry), c1 = word(entry + 8), c2 = word(entry + 16);
	var one:Int64 = 1, zero:Int64 = 0, f = one, left = r;
	while (left-- > 0)
		f = f * 5;
	var p0Lo = c0 * f, p0Hi = multiplyHigh(c0, f);
	var p1Lo = c1 * f, p1Hi = multiplyHigh(c1, f);
	var p2Lo = c2 * f, p2Hi = multiplyHigh(c2, f);
	var s1 = p1Lo + p0Hi, carry1 = unsignedLess(s1, p1Lo) ? one : zero;
	var s2a = p2Lo + p1Hi, carry2a = unsignedLess(s2a, p2Lo) ? one : zero;
	var s2 = s2a + carry1, carry2 = carry2a + (unsignedLess(s2, s2a) ? one : zero);
	var w0 = p0Lo, w1 = s1, w2 = s2, w3 = p2Hi + carry2;
	var k = w3 != zero ? bitLength(w3) : 0;
	var loPart:Int64, hiPart:Int64, rem:Bool;
	if (k == 0) {
		loPart = w1;
		hiPart = w2;
		rem = w0 != zero;
	} else {
		var inv = 64 - k;
		loPart = (w1 >>> k) | (w2 << inv);
		hiPart = (w2 >>> k) | (w3 << inv);
		rem = w0 != zero || (w1 & ((one << k) - one)) != zero;
	}
	if (rem) {
		loPart = loPart + one;
		if (loPart == zero) {
			hiPart = hiPart + one;
			if (hiPart == zero)
				hiPart = 0x8000000000000000;
		}
	}
	var low = zero, high = hiPart;
	if (loPart != zero) {
		high = hiPart + one;
		low = zero - loPart;
	}
	var hi = multiplyHigh(x, high), mid = x * high, sticky = one;
	if ((hi & ((one << (s & 63)) - one)) == zero) {
		var mid2 = multiplyHigh(x, low);
		sticky = unsignedLess(one, mid - mid2) ? one : zero;
		if (unsignedLess(mid, mid2))
			hi = hi - one;
	}
	return (s < 64 ? hi >>> s : zero) | sticky;
}

@:noGc internal inline function word(address:Int):Int64
	return Int64.fromHalves(RuntimeData.loadI32(address + 4), RuntimeData.loadI32(address));

/** Whether `left` is below `right`, both read as unsigned. */
@:noGc internal inline function unsignedLess(left:Int64, right:Int64):Bool {
	var a:UInt64 = cast left, b:UInt64 = cast right;
	return a < b;
}

/** The high 64 bits of the unsigned 128-bit product of x and y. */
@:noGc internal function multiplyHigh(x:Int64, y:Int64):Int64 {
	var mask:Int64 = 0xFFFFFFFF;
	var x0 = x & mask, x1 = x >>> 32, y0 = y & mask, y1 = y >>> 32;
	var p00 = x0 * y0, p01 = x0 * y1, p10 = x1 * y0, p11 = x1 * y1;
	var middle = p10 + (p00 >>> 32) + (p01 & mask);
	return p11 + (middle >>> 32) + (p01 >>> 32);
}

@:noGc internal function bitLength(x:Int64):Int {
	var high = (x >>> 32).toInt(), word = high != 0 ? high : x.toInt(), length = high != 0 ? 32 : 0;
	while (word != 0) {
		word >>>= 1;
		length++;
	}
	return length;
}

@:noGc internal inline function floor(u:Int64):Int64
	return u >>> 2;

@:noGc internal inline function ceil(u:Int64):Int64
	return (u + 3) >>> 2;

@:noGc internal inline function roundHalfEven(u:Int64):Int64
	return (u + 1 + ((u >>> 2) & 1)) >>> 2;

/** floor(x * log10(2)) and floor(x * log2(10)) */
@:noGc internal inline function log10Pow2(x:Int):Int
	return (x * 78913) >> 18;

@:noGc internal inline function log2Pow10(x:Int):Int
	return (x * 108853) >> 15;

internal inline function isDigit(code:Int):Bool
	return code >= "0".code && code <= "9".code;

internal function hasWord(text:String, length:Int, at:Int, word:String):Bool {
	for (index in 0...word.byteLength()) {
		var code = at + index < length ? byteAt(text, at + index) : -1;
		if ((code >= "A".code && code <= "Z".code ? code + 32 : code) != word.utf8Bytes().get(index))
			return false;
	}
	return true;
}

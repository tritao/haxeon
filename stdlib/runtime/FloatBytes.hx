package runtime;

#if !wasm
#error "runtime.FloatBytes is the Wasm backends' float reading; HashLink's runtime has it in C (`__bytes_parse_float`)"
#end

import runtime.FloatExact;
import runtime.FloatText.cutToDouble;
import std.bytes.Bytes;
import std.bytes.BytesBounds.outsideBounds;
import std.text.Storage;

/**
 * The number in the `length` bytes from `offset` of `bytes`, or of the UTF-8 of `text` when `bytes` is null, which the caller
 * found to be all one:
 * [sign] (digits [. digits] | . digits) [e [sign] digits]. Rounded to the nearest double, ties to even, as
 * `runtime.FloatText.parse` rounds the same text; it allocates nothing.
 */
@:noGc function parse(bytes:Null<Bytes>, text:Null<String>, offset:Int, length:Int):Float {
	var end = offset + length, at = offset, negative = false;
	if (at < end && (byte(bytes, text, at) == "+".code || byte(bytes, text, at) == "-".code))
		negative = byte(bytes, text, at++) == "-".code;
	// The first 19 significant digits go to d; `cut` says a later one is nonzero.
	var start = at, d:Int64 = 0, count = 0, exponent = 0, cut = false, whole = true;
	while (at < end) {
		var code = byte(bytes, text, at);
		if (code == ".".code)
			whole = false;
		else if (code < "0".code || code > "9".code)
			break;
		else {
			var digit = code - "0".code;
			if (count > 0 || digit != 0) {
				if (count < 19)
					d = d * 10 + digit;
				else
					cut = cut || digit != 0;
				count++;
			}
			// A digit past the 19th scales what is kept up, one of the fraction that is kept down.
			if (whole) {
				if (count > 19)
					exponent++;
			} else if (count <= 19)
				exponent--;
		}
		at++;
	}
	var digitsEnd = at;
	if (at < end) {
		// At the `e`.
		at++;
		var down = false, value = 0;
		if (at < end && (byte(bytes, text, at) == "+".code || byte(bytes, text, at) == "-".code))
			down = byte(bytes, text, at++) == "-".code;
		while (at < end) {
			if (value < 100000)
				value = value * 10 + byte(bytes, text, at) - "0".code;
			at++;
		}
		exponent += down ? -value : value;
	}
	if (count == 0)
		return negative ? -0.0 : 0.0;
	var result = cutToDouble(d, count, exponent);
	if (cut && cutToDouble(d + 1, count, exponent) != result) {
		var taken = 0, more = false;
		FloatExact.begin();
		for (position in start...digitsEnd) {
			var code = byte(bytes, text, position);
			if (code == ".".code || taken == 0 && code == "0".code)
				continue;
			if (taken < FloatExact.EXACT_DIGITS) {
				FloatExact.digit(code - "0".code);
				taken++;
			} else
				more = more || code != "0".code;
		}
		result = FloatExact.nearest(exponent + 19 - taken, more, result);
	}
	return negative ? -result : result;
}

/** The byte at `at` of `bytes`, or of `text` when `bytes` is null. */
@:noGc internal inline function byte(bytes:Null<Bytes>, text:Null<String>, at:Int):Int {
	if (bytes != null)
		return bytes.get(at);
	if (text == null)
		outsideBounds();
	return Storage.byteAt(text, at);
}

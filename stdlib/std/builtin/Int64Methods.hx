package std.builtin;

import std.builtin.NumberScan.afterSign;
import std.builtin.NumberScan.checkRadix;
import std.builtin.NumberScan.codeAt;
import std.builtin.NumberScan.digitValue;
import std.text.ParseError;
import std.text.Storage;
import std.text.TextIndex;

/**
	Int64 methods written in Haxe. A call `value.name(arguments)` on an `Int64` is typed as `Int64Methods.name(value,
	arguments)` (ADR 0019), and a static marked `@:onType` is named on the type: `Int64.MAX` (ADR 0007 section 26). The
	methods answer what the arithmetic answers, wrapping as 64-bit integers do.
 **/
class Int64Methods {
	/** `Int64.MIN`: the least `Int64`, -9223372036854775808. */
	@:onType public static inline final MIN:Int64 = 0x8000000000000000;

	/** `Int64.MAX`: the greatest `Int64`, 9223372036854775807. */
	@:onType public static inline final MAX:Int64 = 0x7FFFFFFFFFFFFFFF;

	/**
		`Int64.fromHalves(high, low)`: the `Int64` whose high 32 bits are `high` and low 32 bits are `low`, as a wire or a
		memory layout splits one.
	 **/
	@:pure @:noGc @:onType public static inline function fromHalves(high:Int, low:Int):Int64
		return ((high:Int64) << 32) | ((low:Int64) & 0xFFFFFFFF);

	/**
		`Int64.parse(text, radix)`: the `Int64` that `text` is, in base `radix` (2 to 36), read as `Int.parse` reads an `Int`.
		`OutOfRange` beyond the 64-bit range.
	 **/
	@:onType public static function parse(text:String, radix:Int = 10):Result<Int64, ParseError> {
		checkRadix(radix);
		if (text.isEmpty())
			return Err(Empty);
		var end = Storage.end(text), negative = codeAt(text, 0, end) == "-".code, offset = afterSign(text, 0, end);
		if (offset >= end)
			return Err(Invalid(TextIndex(offset)));
		// Accumulated below zero, where the range reaches one further, so the minimum parses; checked before each step.
		var limit = negative ? MIN : -MAX, before = limit / radix, value:Int64 = 0;
		while (offset < end) {
			var at = offset, code = Storage.codePointAt(text, offset), digit = digitValue(code);
			offset += Storage.width(code);
			if (digit >= radix)
				return Err(Invalid(TextIndex(at)));
			if (value < before)
				return Err(OutOfRange);
			value = value * radix;
			if (value < limit + digit)
				return Err(OutOfRange);
			value = value - digit;
		}
		return Ok(negative ? value : -value);
	}
	/** `value.abs()`: `value` without its sign; the minimum stays the minimum. */
	@:pure @:noGc public static inline function abs(value:Int64):Int64
		return value < 0 ? -value : value;

	/** `value.min(other)`: the smaller of the two. */
	@:pure @:noGc public static inline function min(value:Int64, other:Int64):Int64
		return value < other ? value : other;

	/** `value.max(other)`: the larger of the two. */
	@:pure @:noGc public static inline function max(value:Int64, other:Int64):Int64
		return value > other ? value : other;

	/** `value.clamp(low, high)`: `value` brought within `low` and `high`; `low` above `high` is a misuse: it throws. */
	@:pure @:noGc public static function clamp(value:Int64, low:Int64, high:Int64):Int64 {
		if (low > high)
			reversedBounds(low, high);
		return value < low ? low : value > high ? high : value;
	}

	/** `value.sign()`: -1, 0 or 1, as `value` is below, at or above zero. */
	@:pure @:noGc public static inline function sign(value:Int64):Int
		return value < 0 ? -1 : value > 0 ? 1 : 0;

	/**
		`value.toInt()`: the low 32 bits, so a value outside the `Int` range wraps, as `Int` arithmetic does. The compiler
		expands it to the target's own conversion.
	 **/
	@:pure @:noGc public static extern function toInt(value:Int64):Int;

	/** `value.toFloat()`: the nearest `Float`, exact below 2^53. The compiler expands it to the target's own conversion. */
	@:pure @:noGc public static extern function toFloat(value:Int64):Float;
}

@:noReturn @:noGc
internal function reversedBounds(low:Int64, high:Int64):Void
	throw Exception('the low bound $low is above the high bound $high');

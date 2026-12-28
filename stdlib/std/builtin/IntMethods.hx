package std.builtin;

import std.builtin.NumberScan.afterSign;
import std.builtin.NumberScan.checkRadix;
import std.builtin.NumberScan.codeAt;
import std.builtin.NumberScan.digitValue;
import std.text.ParseError;
import std.text.Storage;
import std.text.TextIndex;

/**
	Int methods written in Haxe. A call `value.name(arguments)` on an `Int` is typed as `IntMethods.name(value, arguments)`
	(ADR 0007, section 24), and a static marked `@:onType` is named on the type: `Int.MAX` (section 26). The methods answer
	what the arithmetic answers, wrapping as 32-bit integers do: `Int.MIN.abs()` is `Int.MIN`.
 **/
class IntMethods {
	/** `Int.MIN`: the least `Int`, -2147483648. */
	@:onType public static inline final MIN:Int = 0x80000000;

	/** `Int.MAX`: the greatest `Int`, 2147483647. */
	@:onType public static inline final MAX:Int = 0x7FFFFFFF;

	/**
		`Int.parse(text, radix)`: the `Int` that `text` is, in base `radix` (2 to 36, digits then letters of either case): an
		optional `+` or `-`, then one digit or more, and nothing else. `OutOfRange` beyond the 32-bit range. Haxe's
		`Std.parseInt`, which reads the number a text starts with, is the lenient form.
	 **/
	@:onType public static function parse(text:String, radix:Int = 10):Result<Int, ParseError> {
		checkRadix(radix);
		if (text.isEmpty())
			return Err(Empty);
		var end = Storage.end(text), negative = codeAt(text, 0, end) == "-".code, offset = afterSign(text, 0, end);
		if (offset >= end)
			return Err(Invalid(TextIndex(offset)));
		// Accumulated as a Float, which holds every value up to 2^53 exactly, so the range is checked after each digit.
		var value = 0.0, limit = negative ? 2147483648.0 : 2147483647.0;
		while (offset < end) {
			var at = offset, code = Storage.codePointAt(text, offset), digit = digitValue(code);
			offset += Storage.width(code);
			if (digit >= radix)
				return Err(Invalid(TextIndex(at)));
			value = value * radix + digit;
			if (value > limit)
				return Err(OutOfRange);
		}
		return Ok((negative ? -value : value).toInt());
	}

	/** `value.abs()`: `value` without its sign. */
	@:pure @:noGc public static inline function abs(value:Int):Int
		return value < 0 ? -value : value;

	/** `value.min(other)`: the smaller of the two. */
	@:pure @:noGc public static inline function min(value:Int, other:Int):Int
		return value < other ? value : other;

	/** `value.max(other)`: the larger of the two. */
	@:pure @:noGc public static inline function max(value:Int, other:Int):Int
		return value > other ? value : other;

	/** `value.clamp(low, high)`: `value` brought within `low` and `high`; `low` above `high` is a misuse: it throws. */
	@:pure @:noGc public static function clamp(value:Int, low:Int, high:Int):Int {
		if (low > high)
			reversedBounds(low, high);
		return value < low ? low : value > high ? high : value;
	}

	/** `value.sign()`: -1, 0 or 1, as `value` is below, at or above zero. */
	@:pure @:noGc public static inline function sign(value:Int):Int
		return value < 0 ? -1 : value > 0 ? 1 : 0;
}

@:noReturn @:noGc
internal function reversedBounds(low:Int, high:Int):Void
	throw Exception('the low bound $low is above the high bound $high');

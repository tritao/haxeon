package std.builtin;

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

	/** `value.abs()`: `value` without its sign. */
	@:pure public static inline function abs(value:Int):Int
		return value < 0 ? -value : value;

	/** `value.min(other)`: the smaller of the two. */
	@:pure public static inline function min(value:Int, other:Int):Int
		return value < other ? value : other;

	/** `value.max(other)`: the larger of the two. */
	@:pure public static inline function max(value:Int, other:Int):Int
		return value > other ? value : other;

	/** `value.clamp(low, high)`: `value` brought within `low` and `high`; `low` above `high` is a misuse: it throws. */
	@:pure public static function clamp(value:Int, low:Int, high:Int):Int {
		if (low > high)
			throw new Exception('the low bound $low is above the high bound $high');
		return value < low ? low : value > high ? high : value;
	}

	/** `value.sign()`: -1, 0 or 1, as `value` is below, at or above zero. */
	@:pure public static inline function sign(value:Int):Int
		return value < 0 ? -1 : value > 0 ? 1 : 0;
}

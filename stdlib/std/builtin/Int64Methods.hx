package std.builtin;

/**
	Int64 methods written in Haxe. A call `value.name(arguments)` on an `Int64` is typed as `Int64Methods.name(value,
	arguments)` (ADR 0019). They answer what the arithmetic answers, wrapping as 64-bit integers do.
**/
class Int64Methods {
	/** `value.abs()`: `value` without its sign; the minimum stays the minimum. */
	@:pure public static inline function abs(value:Int64):Int64
		return value < 0 ? -value : value;

	/** `value.min(other)`: the smaller of the two. */
	@:pure public static inline function min(value:Int64, other:Int64):Int64
		return value < other ? value : other;

	/** `value.max(other)`: the larger of the two. */
	@:pure public static inline function max(value:Int64, other:Int64):Int64
		return value > other ? value : other;

	/** `value.clamp(low, high)`: `value` brought within `low` and `high`; `low` above `high` is a misuse: it throws. */
	@:pure public static function clamp(value:Int64, low:Int64, high:Int64):Int64 {
		if (low > high)
			throw new Exception('Int64.clamp: the low bound $low is above the high bound $high');
		return value < low ? low : value > high ? high : value;
	}

	/** `value.sign()`: -1, 0 or 1, as `value` is below, at or above zero. */
	@:pure public static inline function sign(value:Int64):Int
		return value < 0 ? -1 : value > 0 ? 1 : 0;

	/** `value.toInt()`: the low 32 bits, so a value outside the `Int` range wraps, as `Int` arithmetic does. */
	@:pure public static inline function toInt(value:Int64):Int
		return haxe.Int64.toInt(value);

	/** `value.toFloat()`: the nearest `Float`, exact below 2^53. */
	@:pure public static inline function toFloat(value:Int64):Float
		return haxe.Int64.toFloat(value);
}

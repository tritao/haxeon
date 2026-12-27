package std.builtin;

/**
	Float32 methods written in Haxe. A call `value.name(arguments)` on a `Float32` is typed as
	`Float32Methods.name(value, arguments)` (ADR 0007, section 24). They answer a `Float32`, NaN in and NaN out, except
	`toFloat`, `toInt`, `isNaN`, and `isFinite`. A static marked `@:onType` is named on the type: `Float32.PI` (section 26).
 **/
class Float32Methods {
	/** `Float32.MIN`: the least finite `Float32`, approximately -3.4028235e38. */
	@:onType public static inline final MIN:Float32 = -3.4028234663852886e38;

	/** `Float32.MAX`: the greatest finite `Float32`, approximately 3.4028235e38. */
	@:onType public static inline final MAX:Float32 = 3.4028234663852886e38;

	/** `Float32.PI`: the ratio of a circle's circumference to its diameter, rounded to `Float32`. */
	@:onType public static inline final PI:Float32 = 3.1415927410125732;

	/** `Float32.E`: the base of the natural logarithm, rounded to `Float32`. */
	@:onType public static inline final E:Float32 = 2.7182817459106445;

	/** `Float32.POSITIVE_INFINITY`: greater than every finite `Float32`. */
	@:onType public static inline final POSITIVE_INFINITY:Float32 = (1.0:Float32) / (0.0:Float32);

	/** `Float32.NEGATIVE_INFINITY`: less than every finite `Float32`. */
	@:onType public static inline final NEGATIVE_INFINITY:Float32 = (-1.0:Float32) / (0.0:Float32);

	/** `Float32.NaN`: not a number, unequal to every `Float32`, itself too. */
	@:onType public static inline final NaN:Float32 = (0.0:Float32) / (0.0:Float32);

	/** `value.abs()`: `value` without its sign. */
	@:pure public static inline function abs(value:Float32):Float32
		return value < (0.0:Float32) ? -value : value == (0.0:Float32) ? (0.0:Float32) : value;

	/** `value.min(other)`: the smaller of the two; NaN when either is NaN, and -0.0 below 0.0. */
	@:pure public static inline function min(value:Float32, other:Float32):Float32
		return value != value || other != other
			? value + other
			: (value < other ? value : (other < value ? other : ((1.0:Float32) / value < 0 ? value : other)));

	/** `value.max(other)`: the larger of the two; NaN when either is NaN, and 0.0 above -0.0. */
	@:pure public static inline function max(value:Float32, other:Float32):Float32
		return value != value || other != other
			? value + other
			: (value > other ? value : (other > value ? other : ((1.0:Float32) / value < 0 ? other : value)));

	/** `value.clamp(low, high)`: `value` brought within `low` and `high`, NaN staying NaN; `low` above `high` throws. */
	@:pure public static function clamp(value:Float32, low:Float32, high:Float32):Float32 {
		if (low > high)
			throw Exception('the low bound $low is above the high bound $high');
		return value < low ? low : value > high ? high : value;
	}

	/** `value.floor()`: the greatest whole number not above `value`. */
	@:pure public static function floor(value:Float32):Float32 {
		var whole = truncate(value);
		return whole > value ? whole - (1.0:Float32) : whole;
	}

	/** `value.ceil()`: the least whole number not below `value`. */
	@:pure public static function ceil(value:Float32):Float32 {
		var whole = truncate(value);
		return whole < value ? whole + (1.0:Float32) : whole;
	}

	/** `value.round()`: the nearest whole number, a half rounding up: `2.5` is 3, `-2.5` is -2. */
	@:pure public static function round(value:Float32):Float32 {
		var lower = floor(value);
		return value - lower >= (0.5:Float32) ? lower + (1.0:Float32) : lower;
	}

	/** `value.truncate()`: `value` without its fraction, toward zero: `-2.7` is -2. Infinities and NaN stay as they are. */
	@:pure public static function truncate(value:Float32):Float32
		return !(abs(value) < (8388608.0:Float32)) || value == (0.0:Float32) ? value
			: cast((value:Float).toInt(), Float32);

	/** `value.isNaN()`: whether `value` is NaN, the one value not equal to itself. */
	@:pure public static inline function isNaN(value:Float32):Bool
		return value != value;

	/** `value.isFinite()`: whether `value` is neither infinite nor NaN. */
	@:pure public static inline function isFinite(value:Float32):Bool
		return value == value && value != POSITIVE_INFINITY && value != NEGATIVE_INFINITY;

	/** `value.toFloat()`: `value` widened to a 64-bit `Float` without loss. */
	@:pure public static inline function toFloat(value:Float32):Float
		return value;

	/**
		`value.toInt()`: `value` toward zero, as an `Int`. A value beyond the `Int` range gives the nearest bound, and NaN gives 0,
		so every `Float32` has one answer.
	 **/
	@:pure public static inline function toInt(value:Float32):Int
		return (value:Float).toInt();
}

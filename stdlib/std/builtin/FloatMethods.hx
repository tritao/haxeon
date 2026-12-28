package std.builtin;

import std.builtin.NumberScan.afterSign;
import std.builtin.NumberScan.codeAt;
import std.builtin.NumberScan.failure;
import std.builtin.NumberScan.isWordAt;
import std.builtin.NumberScan.skipDigits;
import std.text.ParseError;
import std.text.Storage;
import std.text.TextIndex;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_is_nan")
internal extern function isNaNNative(value:Float):Bool;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_is_finite")
internal extern function isFiniteNative(value:Float):Bool;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_pow")
internal extern function powNative(value:Float, exponent:Float):Float;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_cos")
internal extern function cosNative(value:Float):Float;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_sin")
internal extern function sinNative(value:Float):Float;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_tan")
internal extern function tanNative(value:Float):Float;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_atan2")
internal extern function atan2Native(y:Float, x:Float):Float;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_abs")
internal extern function absNative(value:Float):Float;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_exp")
internal extern function expNative(value:Float):Float;

@:pure @:noGc @:hlNative("haxeon_runtime", "__math_log")
internal extern function logNative(value:Float):Float;

/**
	`value` truncated toward zero, as an `Int64`, without `toInt64`'s bounds: a value outside the range, or NaN, gives an
	unspecified result. Haxe's `Int64.fromFloat` is it.
 **/
@:pure @:noGc @:hlNative("haxeon_runtime", "__int64_from_float")
extern function truncateToInt64(value:Float):Int64;

/**
	The bits of the unsigned integer `value` truncated toward zero, for a cast from a `Float` to a `UInt32` or `UInt64`
	(ADR 0024), which the compiler makes a call of: from 2^63 on, the `Int64` the same 64 bits make. A value outside 0 to
	2^64, or NaN, gives an unspecified result.
 **/
function unsignedBits(value:Float):Int64
	return value >= 9223372036854775808.0 ? truncateToInt64(value - 9223372036854775808.0)
		+ 0x8000000000000000 : truncateToInt64(value);

/**
	Float methods written in Haxe. A call `value.name(arguments)` on a `Float` is typed as `FloatMethods.name(value, arguments)`
	(ADR 0007, section 24). They answer a `Float`, NaN in and NaN out, except `toInt` and `toInt64`, the conversions to the
	integers, and the tests `isNaN` and `isFinite`: rounding is exact for every value however large, and an integer is asked
	for where it is meant, as `value.floor().toInt()`. A static marked `@:onType` is named on the type: `Float.PI` (section
	26).
 **/
class FloatMethods {
	/** `Float.PI`: the ratio of a circle's circumference to its diameter. */
	@:onType public static inline final PI:Float = 3.141592653589793;

	/** `Float.E`: the base of the natural logarithm. */
	@:onType public static inline final E:Float = 2.718281828459045;

	/** `Float.POSITIVE_INFINITY`: greater than every finite `Float`. */
	@:onType public static inline final POSITIVE_INFINITY:Float = 1.0 / 0.0;

	/** `Float.NEGATIVE_INFINITY`: less than every finite `Float`. */
	@:onType public static inline final NEGATIVE_INFINITY:Float = -1.0 / 0.0;

	/** `Float.NaN`: not a number, unequal to every `Float`, itself too. */
	@:onType public static inline final NaN:Float = 0.0 / 0.0;

	/**
		`Float.parse(text)`: the `Float` that `text` is: an optional sign, then digits with an optional `.` and fraction (`1.5`,
		`.5`, `2.`) and an optional exponent (`1e-3`), or `inf`, `infinity` or `nan` in any case, and nothing else.
		`OutOfRange` when the value is too large to be finite. Haxe's `Std.parseFloat` is the lenient form.
	 **/
	@:onType public static function parse(text:String):Result<Float, ParseError> {
		if (text.isEmpty())
			return Err(Empty);
		var end = Storage.end(text), offset = afterSign(text, 0, end);
		if (isWordAt(text, offset, end, "inf") || isWordAt(text, offset, end, "infinity"))
			return Ok(codeAt(text, 0, end) == "-".code ? NEGATIVE_INFINITY : POSITIVE_INFINITY);
		if (isWordAt(text, offset, end, "nan"))
			return Ok(NaN);
		// A digit is one unit wide, so the units a run of them spans count them.
		var start = offset;
		offset = skipDigits(text, offset, end);
		var digits = offset - start;
		if (codeAt(text, offset, end) == ".".code) {
			start = offset + 1;
			offset = skipDigits(text, start, end);
			digits += offset - start;
		}
		if (digits == 0)
			return Err(Invalid(failure(text, offset, end)));
		var exponent = codeAt(text, offset, end);
		if (exponent == "e".code || exponent == "E".code) {
			start = afterSign(text, offset + 1, end);
			offset = skipDigits(text, start, end);
			if (offset == start)
				return Err(Invalid(failure(text, offset, end)));
		}
		if (offset < end)
			return Err(Invalid(TextIndex(offset)));
		var value = runtime.NumberText.parseFloat(text);
		return value.isFinite() ? Ok(value) : Err(OutOfRange);
	}
	/** `value.abs()`: `value` without its sign. */
	@:pure @:noGc public static inline function abs(value:Float):Float
		return absNative(value);

	/** `value.min(other)`: the smaller of the two; NaN when either is NaN, and -0.0 below 0.0. */
	@:pure @:noGc public static inline function min(value:Float, other:Float):Float
		return value != value || other != other
			? value + other : (value < other ? value : (other < value ? other : (1 / value < 0 ? value : other)));

	/** `value.max(other)`: the larger of the two; NaN when either is NaN, and 0.0 above -0.0. */
	@:pure @:noGc public static inline function max(value:Float, other:Float):Float
		return value != value || other != other
			? value + other : (value > other ? value : (other > value ? other : (1 / value < 0 ? other : value)));

	/** `value.clamp(low, high)`: `value` brought within `low` and `high`, NaN staying NaN; `low` above `high` throws. */
	@:pure @:noGc public static function clamp(value:Float, low:Float, high:Float):Float {
		if (low > high)
			reversedBounds(low, high);
		return value < low ? low : value > high ? high : value;
	}

	/** `value.floor()`: the greatest whole number not above `value`. */
	@:pure @:noGc public static function floor(value:Float):Float {
		var whole = truncate(value);
		return whole > value ? whole - 1.0 : whole;
	}

	/** `value.ceil()`: the least whole number not below `value`. */
	@:pure @:noGc public static function ceil(value:Float):Float {
		var whole = truncate(value);
		return whole < value ? whole + 1.0 : whole;
	}

	/** `value.round()`: the nearest whole number, a half rounding up: `2.5` is 3, `-2.5` is -2. */
	@:pure @:noGc public static function round(value:Float):Float {
		var lower = floor(value);
		return value - lower >= 0.5 ? lower + 1.0 : lower;
	}

	/**
		`value.roundTo(places)`: `value` rounded to `places` decimal places (halves up, like `round`), staying a `Float`.
		Negative `places` rounds to powers of 10 (`1234.0.roundTo(-2)` is `1200.0`). Non-finite values stay as they are,
		and a rounded zero is positive `0.0`.
	 **/
	@:pure @:noGc public static function roundTo(value:Float, places:Int):Float {
		if (!isFinite(value) || value == 0.0)
			return value == 0.0 ? 0.0 : value;
		if (places == 0) {
			var r = round(value);
			return r == 0.0 ? 0.0 : r;
		}
		if (places > 0) {
			if (places > 308)
				return value;
			var scale = powNative(10.0, places);
			var scaled = value * scale;
			if (!isFinite(scaled) || !(absNative(scaled) < 4503599627370496.0))
				return value;
			var r = round(scaled) / scale;
			return r == 0.0 ? 0.0 : r;
		}
		if (places < -308)
			return 0.0;
		var factor = powNative(10.0, -places);
		var r = round(value / factor) * factor;
		return r == 0.0 ? 0.0 : r;
	}

	/** `value.truncate()`: `value` without its fraction, toward zero: `-2.7` is -2. Infinities and NaN stay as they are. */
	@:pure @:noGc public static function truncate(value:Float):Float // From 2^52 every Float is whole; below it, the remainder of a division by one is the fraction.
		return !(absNative(value) < 4503599627370496.0) || value == 0.0 ? value : value - value % 1.0;

	/**
		`value.toInt()`: `value` toward zero, as an `Int`. A value beyond the `Int` range gives the nearest bound, and NaN gives 0,
		so every Float has one answer.
	 **/
	@:pure @:noGc public static function toInt(value:Float):Int
		return value != value ? 0 : value >= 2147483647.0 ? 2147483647 : value <= -2147483648.0
			? -2147483648 : value < 0 ? -__math_floor(-value) : __math_floor(value);

	/**
		`value.toInt64()`: `value` toward zero, as an `Int64`. A value beyond the `Int64` range gives the nearest bound, and
		NaN gives 0, as `toInt` does.
	 **/
	@:pure @:noGc public static function toInt64(value:Float):Int64
		return value != value ? 0 : value >= 9223372036854775807.0 ? Int64.MAX
			: value <= -9223372036854775808.0 ? Int64.MIN
			: truncateToInt64(value);

	/** `value.sqrt()`: the square root; NaN below zero. */
	@:pure @:noGc public static inline function sqrt(value:Float):Float
		return __math_sqrt(value);

	/** `value.pow(exponent)`: `value` raised to `exponent`. */
	@:pure @:noGc public static inline function pow(value:Float, exponent:Float):Float
		return powNative(value, exponent);

	/** `value.exp()`: e raised to `value`. */
	@:pure @:noGc public static inline function exp(value:Float):Float
		return expNative(value);

	/** `value.log()`: the natural logarithm; NaN below zero, negative infinity at zero. */
	@:pure @:noGc public static inline function log(value:Float):Float
		return logNative(value);

	/** `angle.sin()`, of an angle in radians. */
	@:pure @:noGc public static inline function sin(angle:Float):Float
		return sinNative(angle);

	/** `angle.cos()`, of an angle in radians. */
	@:pure @:noGc public static inline function cos(angle:Float):Float
		return cosNative(angle);

	/** `angle.tan()`, of an angle in radians. */
	@:pure @:noGc public static inline function tan(angle:Float):Float
		return tanNative(angle);

	/** `y.atan2(x)`: the angle in radians, from -π to π, of the point (`x`, `y`). */
	@:pure @:noGc public static inline function atan2(y:Float, x:Float):Float
		return atan2Native(y, x);

	/** `value.isNaN()`: whether `value` is NaN, the one value not equal to itself. */
	@:pure @:noGc public static inline function isNaN(value:Float):Bool
		return isNaNNative(value);

	/** `value.isFinite()`: whether `value` is neither infinite nor NaN. */
	@:pure @:noGc public static inline function isFinite(value:Float):Bool
		return isFiniteNative(value);
}

@:noReturn @:noGc
internal function reversedBounds(low:Float, high:Float):Void
	throw Exception('the low bound $low is above the high bound $high');

package haxe;

/** `value.low`: the low 32 bits, as Haxe's Int64.low. The compiler maps the field to this function (`PlatformAbi`). */
function int64Low(value:haxe.Int64):Int
	return Int64.toInt(value);

/** `value.high`: the high 32 bits, as Haxe's Int64.high. */
function int64High(value:haxe.Int64):Int
	return Int64.toInt(Int64.shr(value, 32));

/**
 * The bits of the unsigned integer `value` truncated toward zero, for a cast from a Float to a UInt32 or UInt64 (ADR 0024):
 * from 2^63 on, the Int64 the same 64 bits make. A value outside 0 to 2^64, or NaN, gives an unspecified result.
 */
function int64FromUnsignedFloat(value:Float):haxe.Int64
	return value >= 9223372036854775808.0 ? Int64.fromFloat(value - 9223372036854775808.0)
		+ 0x8000000000000000 : Int64.fromFloat(value);

/**
 * A signed 64-bit integer, in two's complement: arithmetic wraps on overflow. The operators work on it as on `Int` (`a + b`,
 * `a << 3`, `a < b`), as do these functions. A shift operator takes its count modulo 64, as `Int`'s takes it modulo 32
 * (`a >>> 64` is `a`); `shl`, `shr` and `ushr` give 0, or -1, for a count outside 0 to 63.
 */
class Int64 {
	/**
	 * The decimal integer `value`, with an optional sign and nothing else. Throws an `Exception` that says why when it is
	 * not one or does not fit in 64 bits (ADR 0033, decision 4): `Int64.parse` answers the same as a `Result`, and Haxe's
	 * `Int64` is the built-in one here, so this class's own name would mean it (ADR 0007 section 26).
	 */
	public static inline function parseString(value:String):haxe.Int64 {
		if (value == null)
			throw new Exception("Cannot parse a null Int64 string");
		return switch std.builtin.Int64Methods.parse(value) {
			case Ok(parsed): parsed;
			case Err(error): throw new Exception('Invalid Int64 string "$value": $error');
		}
	}

	/** `value` in decimal. */
	@:hlNative("haxeon_runtime", "__int64_to_string")
	public static extern function toStr(value:haxe.Int64):String;

	/** Converts to a Float; every integer with |value| < 2^53 is exact. */
	@:hlNative("haxeon_runtime", "__int64_to_float")
	public static extern function toFloat(value:haxe.Int64):Float;

	/** `value`, sign-extended. */
	@:hlNative("haxeon_runtime", "__int64_of_int")
	public static extern function ofInt(value:Int):haxe.Int64;

	/** `value` truncated toward zero. A value outside the range, or NaN, gives an unspecified result. */
	@:hlNative("haxeon_runtime", "__int64_from_float")
	public static extern function fromFloat(value:Float):haxe.Int64;

	/** The integer whose high 32 bits are `high` and low 32 bits are `low`. */
	@:hlNative("haxeon_runtime", "__int64_make")
	public static extern function make(high:Int, low:Int):haxe.Int64;

	/** The low 32 bits of `value`, as an `Int`: `value` itself when it fits. */
	@:hlNative("haxeon_runtime", "__int64_to_int")
	public static extern function toInt(value:haxe.Int64):Int;

	/** `left + right`, wrapping on overflow. */
	@:hlNative("haxeon_runtime", "__int64_add")
	public static extern function add(left:haxe.Int64, right:haxe.Int64):haxe.Int64;

	/** `left - right`, wrapping on overflow. */
	@:hlNative("haxeon_runtime", "__int64_sub")
	public static extern function sub(left:haxe.Int64, right:haxe.Int64):haxe.Int64;

	/** `-value`; the minimum stays the minimum. */
	@:hlNative("haxeon_runtime", "__int64_neg")
	public static extern function neg(value:haxe.Int64):haxe.Int64;

	/** `left * right`, wrapping on overflow. */
	@:hlNative("haxeon_runtime", "__int64_mul")
	public static extern function mul(left:haxe.Int64, right:haxe.Int64):haxe.Int64;

	/** Truncating division, as Haxe's: dividing by zero throws; the minimum divided by -1 wraps to the minimum. */
	@:hlNative("haxeon_runtime", "__int64_div")
	public static extern function div(dividend:haxe.Int64, divisor:haxe.Int64):haxe.Int64;

	/** The remainder of `div`, with the dividend's sign. */
	@:hlNative("haxeon_runtime", "__int64_mod")
	public static extern function mod(dividend:haxe.Int64, divisor:haxe.Int64):haxe.Int64;

	/** The bitwise and of `left` and `right`. */
	@:hlNative("haxeon_runtime", "__int64_and")
	public static extern function and(left:haxe.Int64, right:haxe.Int64):haxe.Int64;

	/** The bitwise or of `left` and `right`. */
	@:hlNative("haxeon_runtime", "__int64_or")
	public static extern function or(left:haxe.Int64, right:haxe.Int64):haxe.Int64;

	/** The bitwise exclusive or of `left` and `right`. */
	@:hlNative("haxeon_runtime", "__int64_xor")
	public static extern function xor(left:haxe.Int64, right:haxe.Int64):haxe.Int64;

	/** `value` shifted left by `shift` bits; 0 for a shift outside 0 to 63. */
	@:hlNative("haxeon_runtime", "__int64_shl")
	public static extern function shl(value:haxe.Int64, shift:Int):haxe.Int64;

	/** `value` shifted right by `shift` bits, keeping its sign; 0 or -1 for a shift outside 0 to 63. */
	@:hlNative("haxeon_runtime", "__int64_shr")
	public static extern function shr(value:haxe.Int64, shift:Int):haxe.Int64;

	/** `value` shifted right by `shift` bits, filling with zeros; 0 for a shift outside 0 to 63. */
	@:hlNative("haxeon_runtime", "__int64_ushr")
	public static extern function ushr(value:haxe.Int64, shift:Int):haxe.Int64;

	/** -1, 0 or 1 as `left` is less than, equal to or greater than `right`, as signed integers. */
	@:hlNative("haxeon_runtime", "__int64_compare")
	public static extern function compare(left:haxe.Int64, right:haxe.Int64):Int;

	/** -1, 0 or 1 as `left` is less than, equal to or greater than `right`, as unsigned integers. */
	@:hlNative("haxeon_runtime", "__int64_unsigned_compare")
	public static extern function ucompare(left:haxe.Int64, right:haxe.Int64):Int;
}

package std;

/**
 * Signed 64-bit integer helpers (`std.Int64`): two's complement, wrapping on overflow. The operators work directly on the
 * built-in `Int64` type (`a + b`, `a << 3`, `a < b`), as do these functions. A shift operator takes its count modulo 64, as
 * `Int`'s takes it modulo 32 (`a >>> 64` is `a`); `shl`, `shr` and `ushr` give 0, or -1, for a count outside 0 to 63.
 */

/** Internal alias for the built-in `Int64` type, used by `haxe.Int64` and `runtime.DynamicOps` across bootstrap stages. */
@:noCompletion typedef BuiltinInt64 = Int64;

/** `value.low`: the low 32 bits, as Haxe's `Int64.low`. The compiler maps the field to this function (`PlatformAbi`). */
@:noGc function int64Low(value:Int64):Int
	return value.toInt();

/** `value.high`: the high 32 bits, as Haxe's `Int64.high`. */
@:noGc function int64High(value:Int64):Int
	return shr(value, 32).toInt();

/**
 * The decimal integer `value`, with an optional sign and nothing else. Throws an `Exception` that says why when it is
 * not one or does not fit in 64 bits (ADR 0033, decision 4): `Int64.parse` answers the same as a `Result`.
 */
inline function parseString(value:Null<String>):Int64 {
	if (value == null)
		throw Exception("Cannot parse a null Int64 string");
	return switch std.builtin.Int64Methods.parse(value) {
		case Ok(parsed): parsed;
		case Err(error): throw Exception('Invalid Int64 string "$value": $error');
	}
}

#if wasm
/** `value` in decimal. */
inline function toStr(value:Int64):String
	return runtime.WasmStrings.int64ToString(value);
#else
/** `value` in decimal. */
@:hlNative("haxeon_runtime", "__int64_to_string")
extern function toStr(value:Int64):String;
#end

/** Converts to a Float; every integer with |value| < 2^53 is exact. */
@:noGc inline function toFloat(value:Int64):Float
	return value.toFloat();

/** `value`, sign-extended. */
@:hlNative("haxeon_runtime", "__int64_of_int") @:noGc
extern function ofInt(value:Int):Int64;

/** `value` truncated toward zero. A value outside the range, or NaN, gives an unspecified result. */
@:noGc inline function fromFloat(value:Float):Int64
	return std.builtin.FloatMethods.truncateToInt64(value);

/** The integer whose high 32 bits are `high` and low 32 bits are `low`. */
@:hlNative("haxeon_runtime", "__int64_make") @:noGc
extern function make(high:Int, low:Int):Int64;

/** The low 32 bits of `value`, as an `Int`: `value` itself when it fits. */
@:noGc inline function toInt(value:Int64):Int
	return value.toInt();

/** `left + right`, wrapping on overflow. */
@:hlNative("haxeon_runtime", "__int64_add") @:noGc
extern function add(left:Int64, right:Int64):Int64;

/** `left - right`, wrapping on overflow. */
@:hlNative("haxeon_runtime", "__int64_sub") @:noGc
extern function sub(left:Int64, right:Int64):Int64;

/** `-value`; the minimum stays the minimum. */
@:hlNative("haxeon_runtime", "__int64_neg") @:noGc
extern function neg(value:Int64):Int64;

/** `left * right`, wrapping on overflow. */
@:hlNative("haxeon_runtime", "__int64_mul") @:noGc
extern function mul(left:Int64, right:Int64):Int64;

/** Truncating division, as Haxe's: dividing by zero throws; the minimum divided by -1 wraps to the minimum. */
@:hlNative("haxeon_runtime", "__int64_div") @:noGc
extern function div(dividend:Int64, divisor:Int64):Int64;

/** The remainder of `div`, with the dividend's sign. */
@:hlNative("haxeon_runtime", "__int64_mod") @:noGc
extern function mod(dividend:Int64, divisor:Int64):Int64;

/** The bitwise and of `left` and `right`. */
@:hlNative("haxeon_runtime", "__int64_and") @:noGc
extern function and(left:Int64, right:Int64):Int64;

/** The bitwise or of `left` and `right`. */
@:hlNative("haxeon_runtime", "__int64_or") @:noGc
extern function or(left:Int64, right:Int64):Int64;

/** The bitwise exclusive or of `left` and `right`. */
@:hlNative("haxeon_runtime", "__int64_xor") @:noGc
extern function xor(left:Int64, right:Int64):Int64;

/** `value` shifted left by `shift` bits; 0 for a shift outside 0 to 63. */
@:hlNative("haxeon_runtime", "__int64_shl") @:noGc
extern function shl(value:Int64, shift:Int):Int64;

/** `value` shifted right by `shift` bits, keeping its sign; 0 or -1 for a shift outside 0 to 63. */
@:hlNative("haxeon_runtime", "__int64_shr") @:noGc
extern function shr(value:Int64, shift:Int):Int64;

/** `value` shifted right by `shift` bits, filling with zeros; 0 for a shift outside 0 to 63. */
@:hlNative("haxeon_runtime", "__int64_ushr") @:noGc
extern function ushr(value:Int64, shift:Int):Int64;

/** -1, 0 or 1 as `left` is less than, equal to or greater than `right`, as signed integers. */
@:hlNative("haxeon_runtime", "__int64_compare") @:noGc
extern function compare(left:Int64, right:Int64):Int;

/** -1, 0 or 1 as `left` is less than, equal to or greater than `right`, as unsigned integers. */
@:hlNative("haxeon_runtime", "__int64_unsigned_compare") @:noGc
extern function ucompare(left:Int64, right:Int64):Int;

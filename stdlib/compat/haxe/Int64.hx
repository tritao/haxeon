package haxe;

/** Haxe's `haxe.Int64`: aliases `std.Int64` and forwards static helpers to `std.Int64`. */
typedef Int64 = std.Int64.BuiltinInt64;

/** `value.low`: the low 32 bits, as Haxe's `Int64.low`. */
inline function int64Low(value:haxe.Int64):Int
	return std.Int64.int64Low(value);

/** `value.high`: the high 32 bits, as Haxe's `Int64.high`. */
inline function int64High(value:haxe.Int64):Int
	return std.Int64.int64High(value);

/** The decimal integer `value`, with an optional sign and nothing else; throws an `Exception` on invalid input. */
inline function parseString(value:Null<String>):haxe.Int64
	return std.Int64.parseString(value);

/** `value` in decimal. */
inline function toStr(value:haxe.Int64):String
	return std.Int64.toStr(value);

/** Converts to a Float; every integer with |value| < 2^53 is exact. */
inline function toFloat(value:haxe.Int64):Float
	return std.Int64.toFloat(value);

/** `value`, sign-extended. */
inline function ofInt(value:Int):haxe.Int64
	return std.Int64.ofInt(value);

/** `value` truncated toward zero. */
inline function fromFloat(value:Float):haxe.Int64
	return std.Int64.fromFloat(value);

/** The integer whose high 32 bits are `high` and low 32 bits are `low`. */
inline function make(high:Int, low:Int):haxe.Int64
	return std.Int64.make(high, low);

/** The low 32 bits of `value`, as an `Int`. */
inline function toInt(value:haxe.Int64):Int
	return std.Int64.toInt(value);

/** `left + right`, wrapping on overflow. */
inline function add(left:haxe.Int64, right:haxe.Int64):haxe.Int64
	return std.Int64.add(left, right);

/** `left - right`, wrapping on overflow. */
inline function sub(left:haxe.Int64, right:haxe.Int64):haxe.Int64
	return std.Int64.sub(left, right);

/** `-value`; the minimum stays the minimum. */
inline function neg(value:haxe.Int64):haxe.Int64
	return std.Int64.neg(value);

/** `left * right`, wrapping on overflow. */
inline function mul(left:haxe.Int64, right:haxe.Int64):haxe.Int64
	return std.Int64.mul(left, right);

/** Truncating division. */
inline function div(dividend:haxe.Int64, divisor:haxe.Int64):haxe.Int64
	return std.Int64.div(dividend, divisor);

/** The remainder of `div`, with the dividend's sign. */
inline function mod(dividend:haxe.Int64, divisor:haxe.Int64):haxe.Int64
	return std.Int64.mod(dividend, divisor);

/** The bitwise and of `left` and `right`. */
inline function and(left:haxe.Int64, right:haxe.Int64):haxe.Int64
	return std.Int64.and(left, right);

/** The bitwise or of `left` and `right`. */
inline function or(left:haxe.Int64, right:haxe.Int64):haxe.Int64
	return std.Int64.or(left, right);

/** The bitwise exclusive or of `left` and `right`. */
inline function xor(left:haxe.Int64, right:haxe.Int64):haxe.Int64
	return std.Int64.xor(left, right);

/** `value` shifted left by `shift` bits; 0 for a shift outside 0 to 63. */
inline function shl(value:haxe.Int64, shift:Int):haxe.Int64
	return std.Int64.shl(value, shift);

/** `value` shifted right by `shift` bits, keeping its sign; 0 or -1 for a shift outside 0 to 63. */
inline function shr(value:haxe.Int64, shift:Int):haxe.Int64
	return std.Int64.shr(value, shift);

/** `value` shifted right by `shift` bits, filling with zeros; 0 for a shift outside 0 to 63. */
inline function ushr(value:haxe.Int64, shift:Int):haxe.Int64
	return std.Int64.ushr(value, shift);

/** -1, 0 or 1 as `left` is less than, equal to or greater than `right`, as signed integers. */
inline function compare(left:haxe.Int64, right:haxe.Int64):Int
	return std.Int64.compare(left, right);

/** -1, 0 or 1 as `left` is less than, equal to or greater than `right`, as unsigned integers. */
inline function ucompare(left:haxe.Int64, right:haxe.Int64):Int
	return std.Int64.ucompare(left, right);

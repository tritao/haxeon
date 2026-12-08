// A literal beyond 32 bits is an Int64 (ADR 0019), a Float where one is expected; Int64 has methods by name, Float has
// toInt64 and Numbers has parseInt64.
import std.text.Numbers;

// A literal beyond 32 bits is a constant, so an inline one folds; the halves below make the low word's sign bit carry.
class Limits {
	public static inline final MAX:Int64 = 0x7FFFFFFFFFFFFFFF;
	public static inline final LOW_ONES:Int64 = 0x1FFFFFFFF;
}

function main():Int {
	var big:Int64 = 5000000000;
	var inferred = 9000000000;
	var negative = -5000000000;
	var minimum = -9223372036854775807 - 1;
	var whole:Float = 5000000000;
	if ('$big $inferred $negative $minimum' != "5000000000 9000000000 -5000000000 -9223372036854775808")
		return 1;
	if (whole != 5e9 || big.toInt() != 705032704 || big.toFloat() != 5e9 || big.high != 1 || big.low != 705032704)
		return 2;
	if (negative.abs() != big || big.min(inferred) != big || big.max(inferred) != inferred || negative.sign() != -1)
		return 3;
	if (big.clamp(0, 10) != 10 || big * 2 + 1 != 10000000001 || big / 3 != 1666666666)
		return 4;
	if ((2.5e12).toInt64() != 2500000000000 || '${(1e300).toInt64()}' != "9223372036854775807"
		|| (-1e300).toInt64() != minimum || (0.0 / 0.0).toInt64() != 0)
		return 5;
	if (Numbers.parseInt64("-9223372036854775808").unwrap() != minimum
		|| '${Numbers.parseInt64("9223372036854775807").unwrap()}' != "9223372036854775807"
		|| Numbers.parseInt64("ff", 16).unwrap() != 255)
		return 6;
	if ('${Numbers.parseInt64("9223372036854775808")}' != "Err(OutOfRange)"
		|| '${Numbers.parseInt64("1x")}' != "Err(Invalid(1))"
		|| '${Numbers.parseInt64("")}' != "Err(Empty)")
		return 7;
	if ('${Limits.MAX}' != "9223372036854775807" || Limits.MAX + 1 != minimum || '${0x8000000000000000}' != '$minimum')
		return 8;
	if ('${Limits.LOW_ONES}' != "8589934591" || '${0xFFFFFFFF00000000}' != "-4294967296"
		|| '${0x100000000}' != "4294967296")
		return 9;
	return 42;
}

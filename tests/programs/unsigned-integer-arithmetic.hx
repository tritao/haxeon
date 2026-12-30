// UInt32 and UInt64 compare, divide, take remainders and shift right as unsigned, and widen to types that hold them
// (ADR 0024).
import runtime.ValueText;

function maximum(values:Array<Int>):UInt32 {
	var largest:UInt32 = 0;
	for (value in values) {
		var unsigned:UInt32 = cast value;
		if (unsigned > largest)
			largest = unsigned;
	}
	return largest;
}

function main():Int {
	var top:UInt32 = 0xFFFFFFFF;
	var high:UInt32 = 0x80000000;
	var one:UInt32 = 1;
	// Unsigned order: 0x80000000 is above 1, where an Int reads it as negative.
	if (!(one < high) || !(high <= top) || top < high || !(high > one))
		return 1;
	if (maximum([1, -1, 7]) != top)
		return 2;
	// Remainder and shift read the value unsigned; addition wraps at 32 bits.
	if (top % 10 != 5 || top >> 28 != 15 || top + 1 != 0)
		return 3;
	// A UInt32 widens to a Float and an Int64 unchanged; dividing gives a Float.
	var wide:Float = top;
	var asInt64:Int64 = top;
	if (wide != 4294967295.0 || asInt64 != 4294967295 || top / 2 != 2147483647.5)
		return 4;
	// A UInt32 with an Int is an Int64, which holds both; with a literal it holds, a UInt32 that wraps.
	var signed = -1;
	var difference = high + signed;
	var minusOne:Int64 = -1;
	if (difference != 2147483647 || one - 2 != top || high - 2147483649 != minusOne)
		return 5;
	// Narrower unsigned integers widen to UInt32.
	var byte:UInt8 = 200;
	var sum = top + byte;
	if (sum != 199)
		return 6;
	// UInt64 divides as an integer, unsigned.
	var all:UInt64 = 0xFFFFFFFFFFFFFFFF;
	var two:UInt64 = 2;
	var halfway:UInt64 = 0x7FFFFFFFFFFFFFFF;
	if (all / two != halfway || all % 10 != 5 || !(two < all) || all >> 63 != 1)
		return 7;
	var allAsFloat:Float = cast all;
	if (allAsFloat != 18446744073709551616.0)
		return 8;
	// A Float cast to an unsigned type truncates to its unsigned value.
	var large = 3000000000.5;
	var truncated:UInt32 = cast large;
	var huge:UInt64 = cast 18446744073709549568.0;
	if (truncated != 3000000000 || huge != 0xFFFFFFFFFFFFF800)
		return 12;
	var widened:UInt64 = top;
	if (widened + 1 != 0x100000000)
		return 9;
	var count:UInt32 = 0xFFFFFFFE;
	count++;
	count++;
	if (count != 0)
		return 10;
	// Text and Dynamic hold the unsigned value.
	var boxed:Dynamic = top;
	if ('$top $all' != "4294967295 18446744073709551615" || ValueText.of(boxed) != "4294967295" || boxed != asInt64)
		return 11;
	return 42;
}

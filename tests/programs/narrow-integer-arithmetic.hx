// Int8, UInt8, Int16 and UInt16 arithmetic (ADR 0024 step 3): each computes in an Int and wraps at its width, a
// literal takes the other operand's type when it fits, two of them have the smallest type that holds both, and each
// widens implicitly to a type that holds all its values.
function widened(value:Int):Int
	return value;

function main():Int {
	var byte:UInt8 = 250;
	var sum = byte + 10;
	if (widened(sum) != 4)
		return 1;
	var small:Int8 = 127;
	small++;
	if (widened(small) != -128)
		return 2;
	var negative:Int8 = -128;
	if (widened(-negative) != -128)
		return 3;
	var word:UInt16 = 65535;
	word += 2;
	if (widened(word) != 1)
		return 4;
	var signedWord:Int16 = 300;
	var product = signedWord * 200;
	if (widened(product) != (60000 << 16) >> 16)
		return 5;
	// Int8 and UInt8 meet in an Int16, which holds both.
	var mixed = small + byte;
	var asInt16:Int16 = mixed;
	if (widened(asInt16) != 122)
		return 6;
	// A literal that the type does not hold stays an Int, and so is the result.
	var big = byte + 1000;
	if (big != 1250)
		return 7;
	var narrowed:UInt8 = cast 513;
	if (widened(narrowed) != 1)
		return 8;
	var fromFloat:Int8 = cast 200.7;
	if (widened(fromFloat) != -56)
		return 9;
	var masked = byte & 0x0f;
	var shifted:UInt8 = byte << 1;
	if (widened(masked) != 10 || widened(shifted) != 244)
		return 10;
	var half = byte / 2;
	if (half != 125.0)
		return 11;
	var asFloat:Float = byte, asInt64:Int64 = negative, asSingle:Float32 = signedWord;
	if (asFloat != 250.0 || asInt64 != -128 || asSingle != 300)
		return 12;
	if (byte % 7 != 5 || byte < 200 || !(small <= 0))
		return 13;
	var boxed:Dynamic = byte;
	if (!(boxed is Int) || boxed != 250 || 'b=$byte' != "b=250")
		return 14;
	var back:UInt8 = cast boxed;
	if (back != byte)
		return 15;
	return 42;
}

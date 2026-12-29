import runtime.FloatBits;
import runtime.SoftFma;

// Math.fma rounds a * b + c once on every target: known cases by their bits, then pseudo-random operands against Wasm's
// software implementation, which every other target's C fma must agree with.

function bits(value:Float):Int64
	return FloatBits.toInt64(value);

function float(value:Int64):Float
	return FloatBits.fromInt64(value);

/** Whether both `Math.fma` and the software implementation give `expected`, bit for bit, or a NaN for a NaN. */
function check(a:Float, b:Float, c:Float, expected:Float):Bool {
	var native = Math.fma(a, b, c), software = SoftFma.fma(a, b, c);
	if (expected != expected)
		return native != native && software != software;
	return bits(native) == bits(expected) && bits(software) == bits(expected);
}

function main():Int {
	var tiny = float(1),
		maxValue = float(0x7fefffffffffffff),
		minNormal = float(0x0010000000000000),
		negativeZero = float(0x8000000000000000),
		infinity = Math.POSITIVE_INFINITY,
		nan = Math.NaN;
	// 2^-52, 2^-53 and 2^-54.
	var epsilon = float(0x3cb0000000000000),
		halfUlp = float(0x3ca0000000000000),
		quarterUlp = float(0x3c90000000000000);

	// One rounding keeps what the product's own rounding would lose.
	if (!check(0.1, 10.0, -1.0, quarterUlp) || Math.fma(0.1, 10.0, -1.0) != 5.551115123125783e-17)
		return 1;
	// (1 + 2^-52) (1 - 2^-52) - 1 = -2^-104, and 1 + 1e-16 is 1.
	if (!check(1.0 + epsilon, 1.0 - epsilon, -1.0, -float(0x3970000000000000))
		|| !check(1.0 + 1e-16, 1.0 - 1e-16, -1.0, -halfUlp))
		return 2;
	// Ties go to even, and anything past the tie rounds away.
	if (!check(1.0, 1.0, halfUlp, 1.0) || !check(1.0, 1.0 + epsilon, halfUlp, 1.0 + 2.0 * epsilon)
		|| !check(1.0, 1.0, float(0x3ca0000000000001), 1.0 + epsilon))
		return 3;
	if (!check(tiny, 0.5, 1.0, 1.0) || !check(1.0, 1.0, tiny, 1.0))
		return 4;

	// Subnormals, and the step into the normal numbers.
	if (!check(tiny, 1.0, tiny, float(2)) || !check(tiny, 0.5, 0.0, 0.0) || !check(tiny, -0.5, 0.0, negativeZero)
		|| !check(tiny, 0.5, tiny, float(2)) || !check(tiny, 0.25, tiny, tiny) || !check(tiny, 0.75, 0.0, tiny)
		|| !check(minNormal, 1.0 - halfUlp, 0.0, minNormal) || !check(minNormal, 0.5, minNormal * 0.5, minNormal)
		|| !check(float(0x000fffffffffffff), 1.0, tiny, minNormal))
		return 5;

	// A product past the largest number that the addend brings back, and results that overflow.
	if (!check(maxValue, 2.0, -maxValue, maxValue) || !check(maxValue, 1.0, maxValue, infinity)
		|| !check(maxValue, -2.0, 0.0, -infinity) || !check(maxValue, 1.0, float(0x7c90000000000000), infinity)
		|| !check(maxValue, 1.0, float(0x7c80000000000000), maxValue)
		|| !check(maxValue, maxValue, -infinity, -infinity))
		return 6;

	// NaN and infinities.
	if (!check(nan, 1.0, 1.0, nan) || !check(1.0, nan, 1.0, nan) || !check(1.0, 1.0, nan, nan)
		|| !check(infinity, 0.0, 1.0, nan) || !check(infinity, 1.0, -infinity, nan)
		|| !check(infinity, -2.0, 1.0, -infinity) || !check(2.0, 3.0, infinity, infinity)
		|| !check(0.0, 3.0, -infinity, -infinity))
		return 7;

	// Signed zeros, as IEEE addition gives them, and exact cancellation gives +0.0.
	if (!check(negativeZero, 0.0, negativeZero, negativeZero)
		|| !check(0.0, 0.0, negativeZero, 0.0) || !check(negativeZero, 0.0, 0.0, 0.0)
		|| !check(negativeZero, negativeZero, negativeZero, 0.0) || !check(2.0, 3.0, -6.0, 0.0)
		|| !check(-2.0, 3.0, 6.0, 0.0))
		return 8;

	// Every exponent range, with addends near the product so that they cancel.
	var state:Int64 = 0x123456789abcdef;
	function next():Int64 {
		state ^= state << 13;
		state ^= state >>> 7;
		state ^= state << 17;
		return state;
	}
	/** A double with random sign and fraction, its exponent within `spread` of `middle`. */
	function random(middle:Int, spread:Int):Float {
		var raw = next();
		var exponent = middle - (spread >> 1) + (raw >>> 40).toInt() % (spread + 1);
		if (exponent < 0)
			exponent = 0;
		if (exponent > 2046)
			exponent = 2046;
		var wide:Int64 = exponent;
		var shape = next() & 0x800fffffffffffff;
		// A third have short fractions, whose sums land on ties.
		if ((raw & 3) == 0)
			shape &= 0xfffffff000000000;
		return float(shape | (wide << 52));
	}
	for (i in 0...60000) {
		var middle = switch i % 4 {
			case 0: 1023;
			case 1: 20;
			case 2: 2030;
			default: (next() >>> 40).toInt() % 2047;
		};
		var a = random(middle, 40), b = random(i % 4 == 1 ? 990 : 1023, 80);
		var product = a * b;
		var c = switch i % 3 {
			case 0: -product;
			case 1: -float(bits(product) + (next() & 7));
			default: random((bits(product) >>> 52).toInt() & 0x7ff, 120);
		};
		var expected = Math.fma(a, b, c), software = SoftFma.fma(a, b, c);
		if (expected == expected ? bits(expected) != bits(software) : software == software)
			return 9;
	}
	return 42;
}

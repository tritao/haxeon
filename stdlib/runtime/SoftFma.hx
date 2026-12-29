package runtime;

/**
 * `a * b + c` rounded once (IEEE 754 fusedMultiplyAdd, to nearest, ties to even), computed with integers, for targets that have no
 * such instruction: Wasm, whose `Math.fma` this is. Elsewhere `Math.fma` calls C's `fma`, which this agrees with bit for bit
 * apart from a NaN's payload.
 */
class SoftFma {
	/** Returns `a * b + c` rounded once (IEEE 754 fused multiply-add, ties to even). */
	@:pure @:noGc public static function fma(a:Float, b:Float, c:Float):Float {
		var aBits = FloatBits.toInt64(a), bBits = FloatBits.toInt64(b), cBits = FloatBits.toInt64(c);
		var aExponent = ((aBits >>> 52) & 0x7ff).toInt(),
			bExponent = ((bBits >>> 52) & 0x7ff).toInt(),
			cExponent = ((cBits >>> 52) & 0x7ff).toInt();
		// An infinite or NaN factor makes the product one too, so plain arithmetic is exact.
		if (aExponent == 0x7ff || bExponent == 0x7ff)
			return a * b + c;
		// A finite product leaves an infinite or NaN addend as it is, even where rounding the product would overflow.
		if (cExponent == 0x7ff)
			return c;
		// A zero factor gives an exact zero product, whose sum with `c` IEEE addition rounds and signs.
		if (a == 0.0 || b == 0.0)
			return a * b + c;
		// The exact product is not zero, so adding a zero changes nothing: round it once, keeping the sign of an underflow.
		if (c == 0.0)
			return a * b;

		// Each magnitude as a 53-bit integer times 2^(exponent - 1075), subnormals normalized.
		var aMantissa = aBits & 0xfffffffffffff,
			bMantissa = bBits & 0xfffffffffffff,
			cMantissa = cBits & 0xfffffffffffff;
		if (aExponent != 0)
			aMantissa |= 0x10000000000000;
		else {
			aExponent = 1;
			while (aMantissa < 0x10000000000000) {
				aMantissa <<= 1;
				aExponent--;
			}
		}
		if (bExponent != 0)
			bMantissa |= 0x10000000000000;
		else {
			bExponent = 1;
			while (bMantissa < 0x10000000000000) {
				bMantissa <<= 1;
				bExponent--;
			}
		}
		if (cExponent != 0)
			cMantissa |= 0x10000000000000;
		else {
			cExponent = 1;
			while (cMantissa < 0x10000000000000) {
				cMantissa <<= 1;
				cExponent--;
			}
		}

		// The exact 106-bit product, from 32-bit halves.
		var aLow = (aMantissa << 32) >>> 32,
			aHigh = aMantissa >>> 32,
			bLow = (bMantissa << 32) >>> 32,
			bHigh = bMantissa >>> 32;
		var lowLow = aLow * bLow, lowHigh = aLow * bHigh, highLow = aHigh * bLow;
		var middle = (lowLow >>> 32) + ((lowHigh << 32) >>> 32) + ((highLow << 32) >>> 32);
		var productLow = (middle << 32) | ((lowLow << 32) >>> 32);
		var productHigh = aHigh * bHigh + (lowHigh >>> 32) + (highLow >>> 32) + (middle >>> 32);

		// Both terms as 128-bit integers with their top bits near bit 125: the product shifted up 20, the addend up 72.
		var xHigh = (productHigh << 20) | (productLow >>> 44), xLow = productLow << 20;
		var xExponent = aExponent + bExponent - 2150 - 20;
		var yHigh = cMantissa << 8, yLow:Int64 = 0;
		var yExponent = cExponent - 1075 - 72;
		var xSign = (aBits ^ bBits) & 0x8000000000000000, ySign = cBits & 0x8000000000000000;

		// Keep the term of the larger scale in x and shift y down to it, gathering the bits that fall off in its lowest bit.
		if (xExponent < yExponent) {
			var high = xHigh, low = xLow, exponent = xExponent, sign = xSign;
			xHigh = yHigh;
			xLow = yLow;
			xExponent = yExponent;
			xSign = ySign;
			yHigh = high;
			yLow = low;
			yExponent = exponent;
			ySign = sign;
		}
		var distance = xExponent - yExponent;
		if (distance >= 128) {
			yHigh = 0;
			yLow = 1;
		} else if (distance >= 64) {
			var lost = yLow != 0 || distance > 64 && (yHigh << (128 - distance)) != 0;
			yLow = yHigh >>> (distance - 64);
			yHigh = 0;
			if (lost)
				yLow |= 1;
		} else if (distance > 0) {
			var lost = (yLow << (64 - distance)) != 0;
			yLow = (yLow >>> distance) | (yHigh << (64 - distance));
			yHigh >>>= distance;
			if (lost)
				yLow |= 1;
		}

		// Both are below 2^127, so the sum does not carry out and a difference's sign shows in its top bit.
		var sign = xSign, high:Int64 = 0, low:Int64 = 0;
		if (xSign == ySign) {
			low = xLow + yLow;
			// Unsigned `low < xLow`: a carry.
			high = xHigh + yHigh + (low + 0x8000000000000000 < xLow + 0x8000000000000000 ? 1 : 0);
		} else {
			low = xLow - yLow;
			high = xHigh - yHigh - (xLow + 0x8000000000000000 < yLow + 0x8000000000000000 ? 1 : 0);
			if (high < 0) {
				sign = ySign;
				high = -high - (low != 0 ? 1 : 0);
				low = -low;
			}
		}
		// Exact cancellation gives +0.0.
		if (high == 0 && low == 0)
			return 0.0;

		var top = high != 0 ? 64 : 0, rest = high != 0 ? high : low;
		while (rest != 1) {
			rest >>>= 1;
			top++;
		}
		// Keep 53 bits, or fewer where the lowest would weigh less than the smallest subnormal, 2^-1074.
		var shift = top - 52;
		if (shift < -1074 - xExponent)
			shift = -1074 - xExponent;
		var kept:Int64 = 0;
		if (shift <= 0)
			kept = low << -shift;
		else if (shift < 128) {
			// One more bit than is kept, to round with, and whether anything lies below it.
			var cut = shift - 1;
			var below = false;
			if (cut >= 64) {
				kept = high >>> (cut - 64);
				below = low != 0 || cut > 64 && (high << (128 - cut)) != 0;
			} else if (cut > 0) {
				kept = (low >>> cut) | (high << (64 - cut));
				below = (low << (64 - cut)) != 0;
			} else
				kept = low;
			var half = (kept & 1) != 0;
			kept >>>= 1;
			if (half && (below || (kept & 1) != 0))
				kept += 1;
		}

		// A normal result's leading bit adds one to the exponent field, and rounding up to 2^53 adds two; a subnormal has the
		// field 0. Past the largest finite number is infinity.
		var field = xExponent + shift + 1074;
		if (field >= 2047)
			return FloatBits.fromInt64(sign | 0x7ff0000000000000);
		var one:Int64 = field;
		var result = (one << 52) + kept;
		if (result >= 0x7ff0000000000000)
			result = 0x7ff0000000000000;
		return FloatBits.fromInt64(sign | result);
	}
}

package runtime;

/**
	Decimal to double conversion, correctly rounded with ties to even as C's `strtod` gives it, for targets that parse in
	Haxe. An estimate from the leading digits is exact on Clinger's fast path; otherwise it is corrected one step at a time
	by comparing the exact decimal with the halfway points beside the candidate, in big integers.
**/
class DecimalToFloat {
	/**
		Significant digits kept. A longer tail is kept as one nonzero sticky digit: a halfway point between doubles has
		fewer significant digits than this, so the digits past it only decide which side of one the value is on.
	**/
	public static inline final MAX_DIGITS = 800;

	/**
		The double nearest `digits × 10^exponent`. `digits` are decimal digit values, most significant first, the first
		nonzero; none gives 0.
	**/
	public static function nearest(digits:Array<Int>, exponent:Int):Float {
		var count = digits.length;
		if (count == 0)
			return 0.0;
		// The value is at least 10^(count + exponent - 1) and below 10^(count + exponent).
		if (count + exponent > 310)
			return std.math.Constants.POSITIVE_INFINITY;
		if (count + exponent < -324)
			return 0.0;
		var leading = count < 17 ? count : 17, mantissa = 0.0;
		for (index in 0...leading)
			mantissa = mantissa * 10 + digits[index];
		var scale = exponent + count - leading;
		// Below 10^15 the mantissa is exact, as is every power of ten to 10^22: one rounding, so the nearest double.
		if (count <= 15 && scale >= -22 && scale <= 22)
			return scale < 0 ? mantissa / exactPowerOfTen(-scale) : mantissa * exactPowerOfTen(scale);
		// Two steps keep the estimate from overflowing or underflowing before the last one.
		var estimate = scale < -290 ? mantissa * 1e-290 * powerOfTen(scale + 290) : scale > 290
			? mantissa * powerOfTen(scale - 290) * 1e290 : mantissa * powerOfTen(scale);
		return correct(digits, exponent, estimate);
	}

	/**
		10^`power` within a few units in the last place, by squaring: `correct` makes the estimate exact, and `Math.pow` would be
		a host import on Wasm32.
	**/
	static function powerOfTen(power:Int):Float {
		var remaining = power < 0 ? -power : power, factor = 10.0, value = 1.0;
		while (remaining > 0) {
			if (remaining & 1 != 0)
				value *= factor;
			factor *= factor;
			remaining >>= 1;
		}
		return power < 0 ? 1 / value : value;
	}

	static function exactPowerOfTen(power:Int):Float {
		var value = 1.0;
		for (_ in 0...power)
			value *= 10;
		return value;
	}

	/** Moves `estimate` one double at a time until `digits × 10^exponent` lies within the halfway points beside it. */
	static function correct(digits:Array<Int>, exponent:Int, estimate:Float):Float {
		var maxFinite = haxe.Int64.make(0x7FEFFFFF, -1), fractionMask = haxe.Int64.make(0xFFFFF, -1);
		var decimal = BigNatural.ofDigits(digits);
		// The decimal's power of five goes on the side where it is positive; its power of two is applied per comparison.
		if (exponent > 0)
			BigNatural.multiplyPowerOfFive(decimal, exponent);
		var fives = exponent < 0 ? BigNatural.powerOfFive(-exponent) : [1];
		var bits = estimate == std.math.Constants.POSITIVE_INFINITY ? maxFinite : FloatBits.toInt64(estimate);
		while (true) {
			var field = haxe.Int64.toInt(bits >>> 52), fraction = bits & fractionMask;
			var significand = field == 0 ? fraction : fraction | haxe.Int64.make(0x100000, 0);
			var power = field == 0 ? -1074 : field - 1075;
			var odd = (haxe.Int64.toInt(significand) & 1) != 0;
			// The halfway point to the next double is (2m + 1) × 2^(e - 1).
			var above = compare(decimal, fives, exponent, significand * 2 + 1, power - 1);
			if (above > 0 || above == 0 && odd) {
				if (bits == maxFinite)
					return std.math.Constants.POSITIVE_INFINITY;
				bits = bits + 1;
				continue;
			}
			if (bits == 0)
				return 0.0;
			// Just above a power of two the previous double is half as far away.
			var below = fraction == 0 && field > 1 ? compare(decimal, fives, exponent, significand * 4 - 1,
				power - 2) : compare(decimal, fives, exponent, significand * 2 - 1, power - 1);
			if (below < 0 || below == 0 && odd) {
				bits = bits - 1;
				continue;
			}
			return FloatBits.fromInt64(bits);
		}
	}

	/**
		The sign of `digits × 10^exponent - halfway × 2^power`: `decimal` is the digits with the power of five of a
		positive exponent, `fives` the power of five of a negative one, so only powers of two are left to apply.
	**/
	static function compare(decimal:Array<Int>, fives:Array<Int>, exponent:Int, halfway:haxe.Int64, power:Int):Int {
		var left = decimal.copy(), right = BigNatural.multiply(fives, BigNatural.ofInt64(halfway));
		var shift = exponent - power;
		return shift > 0 ? BigNatural.compare(BigNatural.shiftLeft(left, shift),
			right) : BigNatural.compare(left, BigNatural.shiftLeft(right, -shift));
	}
}

/** Natural numbers as arrays of 15-bit limbs, least significant first, so a limb product with its carry fits in an Int. */
private class BigNatural {
	static inline final BITS = 15;
	static inline final MASK = 0x7FFF;

	public static function ofDigits(digits:Array<Int>):Array<Int> {
		var value = [0], index = 0;
		while (index < digits.length) {
			var chunk = 0, scale = 1;
			while (index < digits.length && scale < 10000) {
				chunk = chunk * 10 + digits[index++];
				scale *= 10;
			}
			multiplySmall(value, scale);
			addSmall(value, chunk);
		}
		return value;
	}

	public static function ofInt64(value:haxe.Int64):Array<Int> {
		var limbs = [];
		while (value != 0) {
			limbs.push(haxe.Int64.toInt(value) & MASK);
			value = value >>> BITS;
		}
		return limbs.length == 0 ? [0] : limbs;
	}

	public static function powerOfFive(power:Int):Array<Int> {
		var value = [1];
		multiplyPowerOfFive(value, power);
		return value;
	}

	public static function multiplyPowerOfFive(value:Array<Int>, power:Int):Void {
		// 5^6 is the largest power of five below 2^15.
		while (power >= 6) {
			multiplySmall(value, 15625);
			power -= 6;
		}
		var rest = 1;
		for (_ in 0...power)
			rest *= 5;
		multiplySmall(value, rest);
	}

	/** Multiplies in place by `factor`, at most 2^15. */
	static function multiplySmall(value:Array<Int>, factor:Int):Void {
		var carry = 0;
		for (index in 0...value.length) {
			var product = value[index] * factor + carry;
			value[index] = product & MASK;
			carry = product >>> BITS;
		}
		while (carry != 0) {
			value.push(carry & MASK);
			carry = carry >>> BITS;
		}
	}

	static function addSmall(value:Array<Int>, addend:Int):Void {
		var index = 0, carry = addend;
		while (carry != 0) {
			if (index == value.length)
				value.push(0);
			var sum = value[index] + carry;
			value[index++] = sum & MASK;
			carry = sum >>> BITS;
		}
	}

	public static function multiply(left:Array<Int>, right:Array<Int>):Array<Int> {
		var product = [for (_ in 0...left.length + right.length) 0];
		for (row in 0...right.length) {
			var factor = right[row], carry = 0;
			for (column in 0...left.length) {
				var sum = product[row + column] + left[column] * factor + carry;
				product[row + column] = sum & MASK;
				carry = sum >>> BITS;
			}
			var at = row + left.length;
			while (carry != 0) {
				var sum = product[at] + carry;
				product[at++] = sum & MASK;
				carry = sum >>> BITS;
			}
		}
		return product;
	}

	/** `value` times 2^`shift`, reusing `value`. */
	public static function shiftLeft(value:Array<Int>, shift:Int):Array<Int> {
		var bits = shift % BITS, carry = 0;
		if (bits != 0)
			for (index in 0...value.length) {
				var shifted = (value[index] << bits) | carry;
				value[index] = shifted & MASK;
				carry = shifted >>> BITS;
			}
		if (carry != 0)
			value.push(carry);
		var limbs = (shift / BITS).toInt();
		return limbs == 0 ? value : [for (_ in 0...limbs) 0].concat(value);
	}

	public static function compare(left:Array<Int>, right:Array<Int>):Int {
		var leftLength = significantLength(left), rightLength = significantLength(right);
		if (leftLength != rightLength)
			return leftLength < rightLength ? -1 : 1;
		var index = leftLength;
		while (index-- > 0)
			if (left[index] != right[index])
				return left[index] < right[index] ? -1 : 1;
		return 0;
	}

	static function significantLength(value:Array<Int>):Int {
		var length = value.length;
		while (length > 0 && value[length - 1] == 0)
			length--;
		return length;
	}
}

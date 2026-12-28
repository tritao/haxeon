package runtime;

#if !wasm
#error "runtime.FloatExact is the Wasm backends' exact float rounding; HashLink's runtime has it in C (float_text.c)"
#end

import runtime.FloatBits;

/*
 * The last step of reading a number of more than 19 significant digits, where its first 19 leave it beside a halfway point
 * between two doubles: an exact comparison in big integers. They lie in two arrays made once, as a Wasm program has one thread,
 * so that it allocates nothing and a `@:noGc` function can read numbers. A caller calls `begin`, then `digit` for each
 * significant digit, then `nearest`.
 */

/** Digits past this many only matter as a sticky bit: a halfway point between doubles has fewer significant digits. */
internal inline final EXACT_DIGITS = 800;

/**
 * The most 16-bit limbs a number has. `EXACT_DIGITS` digits take 2,658 bits, and the halfway point's 54 bits times the largest
 * power of five, 5^1124, take 2,664; the powers of two only bring the smaller of the two to the size of the other.
 */
internal inline final LIMBS = 192;

/** The length of a number's array: its count of limbs and the limbs. */
internal inline final CELLS = LIMBS + 1;

/**
 * The digits read, and the halfway point: natural numbers, the count of limbs first, then the limbs, least first. Each is one
 * allocation of a constant length, so a program that reads no float leaves them out (`compiler.ir.analysis.IrEntryPrune`).
 */
internal final decimal = new Array<Int>(CELLS);

internal final halfway = new Array<Int>(CELLS);

/** Starts a number without digits. */
@:noGc internal function begin():Void
	decimal[0] = 0;

/** Adds the decimal digit `value` at the end of the number. */
@:noGc internal function digit(value:Int):Void
	multiplyAdd(decimal, 10, value);

/**
 * Between the adjacent doubles `low` and its successor, the one nearest the digits given times 10^`scale`; `more` says that nonzero
 * digits follow them.
 */
@:noGc internal function nearest(scale:Int, more:Bool, low:Float):Float {
	var bits = FloatBits.toInt64(low), field = (bits >>> 52).toInt();
	var m = bits & 0xFFFFFFFFFFFFF, e = -1074;
	if (field != 0) {
		m = m | 0x10000000000000;
		e = field - 1075;
	}
	m = m * 2 + 1;
	for (index in 0...4)
		halfway[index + 1] = (m >>> (index * 16)).toInt() & 0xFFFF;
	halfway[0] = 4;
	// decimal * 10^scale against halfway * 2^(e - 1), each side's powers moved to where they are positive.
	var twoDecimal = 0, twoHalfway = 0;
	if (scale >= 0) {
		multiplyPowerOfFive(decimal, scale);
		twoDecimal += scale;
	} else {
		multiplyPowerOfFive(halfway, -scale);
		twoHalfway -= scale;
	}
	if (e - 1 >= 0)
		twoHalfway += e - 1;
	else
		twoDecimal += 1 - e;
	var common = twoDecimal < twoHalfway ? twoDecimal : twoHalfway;
	shiftLeft(decimal, twoDecimal - common);
	shiftLeft(halfway, twoHalfway - common);
	var order = compare(decimal, halfway);
	if (order < 0 || order == 0 && !more && (bits.toInt() & 1) == 0)
		return low;
	return FloatBits.fromInt64(bits + 1);
}

@:noGc internal function multiplyAdd(value:Array<Int>, factor:Int, addend:Int):Void {
	var carry = addend, count = value[0];
	for (index in 1...count + 1) {
		carry += value[index] * factor;
		value[index] = carry & 0xFFFF;
		carry >>>= 16;
	}
	if (carry != 0) {
		value[count + 1] = carry;
		value[0] = count + 1;
	}
}

@:noGc internal function multiplyPowerOfFive(value:Array<Int>, power:Int):Void {
	var left = power;
	while (left >= 6) {
		multiplyAdd(value, 15625, 0);
		left -= 6;
	}
	var factor = 1;
	while (left-- > 0)
		factor *= 5;
	if (factor > 1)
		multiplyAdd(value, factor, 0);
}

@:noGc internal function shiftLeft(value:Array<Int>, shift:Int):Void {
	var bits = shift & 15, limbs = shift >> 4;
	if (bits != 0)
		multiplyAdd(value, 1 << bits, 0);
	if (limbs == 0)
		return;
	var index = value[0];
	while (index > 0) {
		value[index + limbs] = value[index];
		index--;
	}
	for (at in 1...limbs + 1)
		value[at] = 0;
	value[0] += limbs;
}

@:noGc internal function compare(left:Array<Int>, right:Array<Int>):Int {
	var leftLength = significantLength(left), rightLength = significantLength(right);
	if (leftLength != rightLength)
		return leftLength < rightLength ? -1 : 1;
	var index = leftLength;
	while (index > 0) {
		if (left[index] != right[index])
			return left[index] < right[index] ? -1 : 1;
		index--;
	}
	return 0;
}

@:noGc internal function significantLength(value:Array<Int>):Int {
	var length = value[0];
	while (length > 0 && value[length] == 0)
		length--;
	return length;
}

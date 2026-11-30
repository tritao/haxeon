// Negating a Float flips its sign, zero's included: -(0.0) is -0.0, which 1 / x tells apart, and -(-0.0) is 0.0.
function zero():Float
	return 0.0;

function main():Int {
	var positive = zero(), negative = -positive;
	if (1 / negative > 0 || 1 / -negative < 0 || 1 / -0.0 > 0)
		return 1;
	if (-(1.5) != -1.5 || -(-2.0) != 2.0 || !Math.isNaN(-(0.0 / 0.0)))
		return 2;
	var count = 3;
	return -count == -3 ? 42 : 3;
}

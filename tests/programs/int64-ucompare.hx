import haxe.Int64;

// Int64.ucompare orders the words as unsigned: a negative value is above every non-negative one, and equal words compare
// equal; Int64.compare keeps the signed order.
function main():Int {
	var minusOne = Int64.ofInt(-1), one = Int64.ofInt(1), minimum = Int64.make(0x80000000, 0);
	if (Int64.ucompare(minusOne, one) <= 0 || Int64.compare(minusOne, one) >= 0)
		return 1;
	if (Int64.ucompare(one, minusOne) >= 0 || Int64.ucompare(minimum, Int64.make(0x7FFFFFFF, -1)) <= 0)
		return 2;
	if (Int64.ucompare(minusOne, Int64.make(-1, -1)) != 0 || Int64.ucompare(Int64.ofInt(0), Int64.ofInt(0)) != 0)
		return 3;
	return 42;
}

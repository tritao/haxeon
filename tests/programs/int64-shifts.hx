import haxe.Int64;

// A shift operator takes its count modulo 64, as Int's takes it modulo 32; Int64.shl, shr and ushr give 0, or -1 for a
// negative value shifted right, for a count outside 0 to 63. The count is a variable so no backend can fold it.
function main():Int {
	var one = Int64.ofInt(1), minimum = Int64.make(0x80000000, 0), minusOne = Int64.ofInt(-1);
	var counts = [64, 65, 74, -1];
	var masked = [0, 1, 10, 63];
	for (index in 0...counts.length) {
		var count = counts[index], same = masked[index];
		if (one << count != one << same || minimum >> count != minimum >> same || minimum >>> count != minimum >>> same)
			return 1 + index;
		if (Int64.shl(one, count) != 0 || Int64.ushr(minimum, count) != 0 || Int64.shr(minimum, count) != minusOne
			|| Int64.shr(one, count) != 0)
			return 10 + index;
	}
	if (minimum >>> 74 != Int64.make(0x200000, 0) || one << 63 != minimum || minimum >> 63 != minusOne)
		return 20;
	var intCount = 33;
	if (1 << intCount != 2)
		return 21;
	return 42;
}

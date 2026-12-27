// Regression test for pre-sized array comprehensions, streamed flattened comprehensions, and Array.map/filter/join.
class Box {
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

function main():Int {
	// Range comprehension: pre-sized
	var doubled = [for (i in 0...10) i * 2];
	if (doubled.length != 10 || doubled[0] != 0 || doubled[9] != 18)
		return 1;

	// Negative / empty ranges
	var emptyDesc = [for (i in 5...2) i];
	var emptySame = [for (i in 4...4) i];
	var negRange = [for (i in -3...2) i];
	if (emptyDesc.length != 0 || emptySame.length != 0)
		return 2;
	if (negRange.length != 5 || negRange[0] != -3 || negRange[4] != 1)
		return 3;

	// Array comprehension: pre-sized
	var arr = [1, 2, 3, 4, 5];
	var inc = [for (x in arr) x + 1];
	if (inc.length != 5 || inc[0] != 2 || inc[4] != 6)
		return 4;

	// Empty array comprehension
	var empty:Array<Int> = [];
	var emptyOut = [for (x in empty) x + 1];
	if (emptyOut.length != 0)
		return 5;

	// Filtered comprehensions (must NOT over-size!)
	var evens = [for (i in 0...10) if (i % 2 == 0) i];
	if (evens.length != 5 || evens.join(",") != "0,2,4,6,8")
		return 6;
	var noneMatch = [for (i in 0...10) if (i > 100) i];
	if (noneMatch.length != 0)
		return 7;
	var filteredArr = [for (x in arr) if (x > 2) x * 10];
	if (filteredArr.length != 3 || filteredArr.join(",") != "30,40,50")
		return 8;

	// Nested array-of-arrays comprehension
	var grid = [for (r in 0...3) [for (c in 0...4) r * 10 + c]];
	if (grid.length != 3 || grid[0].length != 4 || grid[2][3] != 23)
		return 9;

	// Flattened nested comprehensions (streamed without temporary inner arrays)
	var flat2 = [for (i in 0...4) for (j in 0...3) i * 10 + j];
	if (flat2.length != 12 || flat2[0] != 0 || flat2[5] != 12 || flat2[11] != 32)
		return 10;

	var triangular = [for (i in 0...5) for (j in 0...i) j];
	if (triangular.length != 10 || triangular.join(",") != "0,0,1,0,1,2,0,1,2,3")
		return 11;

	var flat3 = [for (i in 0...2) for (j in 0...2) for (k in 0...2) i * 4 + j * 2 + k];
	if (flat3.length != 8 || flat3.join(",") != "0,1,2,3,4,5,6,7")
		return 12;

	var flatFiltered = [for (i in 0...5) if (i % 2 == 1) for (j in 0...3) if (j != 1) i * 10 + j];
	if (flatFiltered.length != 4 || flatFiltered.join(",") != "10,12,30,32")
		return 13;

	var flatWithBreak = [for (i in 0...3) for (j in 0...5) {
		if (j == 2)
			break;
		i * 10 + j;
	}];
	if (flatWithBreak.length != 6 || flatWithBreak.join(",") != "0,1,10,11,20,21")
		return 14;

	// Array.map / Array.filter / Array.join
	var mapped = arr.map(x -> x * 3);
	if (mapped.length != 5 || mapped.join(",") != "3,6,9,12,15")
		return 15;

	var mappedEmpty = empty.map(x -> x * 3);
	if (mappedEmpty.length != 0)
		return 16;

	var boxes = arr.map(x -> new Box(x * 2));
	var filteredBoxes = boxes.filter(b -> b.value >= 6).map(b -> b.value);
	if (filteredBoxes.length != 3 || filteredBoxes.join("-") != "6-8-10")
		return 17;

	var filteredEmpty = empty.filter(x -> x > 0);
	if (filteredEmpty.length != 0)
		return 18;

	return 42;
}

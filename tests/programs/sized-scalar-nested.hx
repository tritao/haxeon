// Arrays of sized scalars nest in arrays and maps, come back from a Dynamic and from reference slots, and keep their own
// element type there: an Array<UInt8> read back through Dynamic is checked against UInt8's arrays, not Int's (ADR 0024).

class Holder {
	public function new() {}
}

function main():Int {
	var rows:Array<Array<UInt8>> = [[1, 2], [3]];
	var total = 0;
	for (row in rows)
		for (value in row)
			total += value;
	if (total != 6)
		return 1;
	var wide:Map<Int, Array<UInt32>> = [1 => [4000000000, 1]];
	var wideFirst = wide[1];
	if (wideFirst == null || wideFirst[0] != 4000000000)
		return 2;
	var maybe:Map<Int, Null<Array<UInt8>>> = [1 => [7], 2 => null];
	var maybeFirst = maybe[1];
	if (maybeFirst == null || maybeFirst[0] != 7 || maybe[2] != null)
		return 3;
	var holder = new Holder();
	var owned:Map<Holder, UInt8> = [holder => 200];
	if (owned[holder] != 200)
		return 4;
	var counts:Map<String, UInt8> = ["a" => 1, "b" => 2];
	if (Lambda.count(counts) != 2)
		return 5;
	var boxed:Dynamic = rows[0];
	var back:Array<UInt8> = boxed;
	if (back[1] != 2)
		return 6;
	var signed:Array<Dynamic> = [[(-5:Int8)]];
	var narrow:Array<Int8> = signed[0];
	if (narrow[0] != -5)
		return 7;
	return 42;
}

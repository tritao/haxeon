// The HashLink JIT records which value each local holds at its assignments (tracked values), then removes the phis a join
// does not need and renumbers the rest. A local assigned from a join through a conversion the JIT emits as a copy (an object
// to Dynamic) records the join's phi; each join here also makes phis for the untouched locals that the JIT removes again, so
// by the fourth join a recorded phi's number is past the phis that remain. The JIT must rename recorded values as it renames
// operands, or its register pass writes past its values (fork 3c2cf772; the pass now rejects such a value at once).
class Choice {
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

function main():Int {
	var first = new Choice(1), second = new Choice(2), total = 0;
	var picked0 = total % 2 == 0 ? first : second;
	var value0:Dynamic = picked0;
	total += (value0:Choice).value;
	var picked1 = total % 3 == 0 ? first : second;
	var value1:Dynamic = picked1;
	total += (value1:Choice).value;
	var picked2 = total % 4 == 0 ? first : second;
	var value2:Dynamic = picked2;
	total += (value2:Choice).value;
	var picked3 = total % 5 == 0 ? first : second;
	var value3:Dynamic = picked3;
	total += (value3:Choice).value;
	var picked4 = total % 6 == 0 ? first : second;
	var value4:Dynamic = picked4;
	total += (value4:Choice).value;
	var picked5 = total % 7 == 0 ? first : second;
	var value5:Dynamic = picked5;
	total += (value5:Choice).value;
	var picked6 = total % 8 == 0 ? first : second;
	var value6:Dynamic = picked6;
	total += (value6:Choice).value;
	var picked7 = total % 9 == 0 ? first : second;
	var value7:Dynamic = picked7;
	total += (value7:Choice).value;
	return total == 10 ? 42 : 1;
}

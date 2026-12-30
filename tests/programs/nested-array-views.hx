// Arrays of arrays across Dynamic (ADR 0034): an inner array made for dynamic values takes its element type, a mismatched
// one is rejected before any typed read, and every typed read of a nested array sees storage of its element type.
import compiler.core.DynamicJson;
import runtime.ValueText;

function fails(action:() -> Void, fragment:String):Bool {
	try
		action()
	catch (error:Dynamic)
		return ValueText.of(error).utf8Bytes().indexOf(fragment) >= 0;
	return false;
}

function sum(rows:Array<Array<Int>>):Int {
	var total = 0;
	for (row in rows)
		for (value in row)
			total += value;
	return total;
}

function main():Int {
	// JSON makes dynamic storage at every level; the typed view reads it as Int.
	var decoded:Array<Array<Int>> = DynamicJson.parse("[[1, 2], [3], []]");
	if (decoded.length != 3 || decoded[0][1] != 2 || sum(decoded) != 6)
		return 1;
	decoded[1].push(4);
	if (decoded[1][1] != 4 || sum(decoded) != 10)
		return 2;

	// Three levels.
	var cube:Array<Array<Array<Int>>> = DynamicJson.parse("[[[1], [2, 3]], [[4]]]");
	if (cube[0][1][1] != 3 || cube[1][0][0] != 4)
		return 3;

	// Strings and floats inside.
	var words:Array<Array<String>> = DynamicJson.parse('[["a", "b"], ["c"]]');
	if (words[0][1] + words[1][0] != "bc")
		return 4;
	var reals:Array<Array<Float>> = DynamicJson.parse("[[0.5], [1.5, 2]]");
	if (reals[1][0] + reals[1][1] != 3.5)
		return 5;

	// An inner value of another type is rejected before it is read as Int.
	if (!fails(() -> {
		var mixed:Array<Array<Int>> = DynamicJson.parse('[[1], ["x"]]');
		if (mixed[1][0] == 0)
			throw "read a String as Int";
	}, "Array element type mismatch"))
		return 6;

	// A write through an Array<Dynamic> view of nested storage: a dynamic inner array takes the element type, an array of
	// another element type is rejected before a typed read sees it.
	var rows:Array<Array<Int>> = [[1], [2]];
	var rowsAsDynamic:Dynamic = rows;
	var view:Array<Dynamic> = rowsAsDynamic;
	view[0] = DynamicJson.parse("[7, 8]");
	if (rows[0][1] != 8 || sum(rows) != 17)
		return 7;
	if (!fails(() -> {
		view[1] = ["y"];
		if (rows[1][0] == 0)
			throw "read a String as Int";
	}, "Array element type mismatch"))
		return 8;
	view.push(DynamicJson.parse("[5]"));
	if (rows.length != 3 || rows[2][0] != 5)
		return 9;

	// One inner array held by two outer arrays is the same array through both.
	var shared = [1, 2];
	var first:Array<Array<Int>> = [shared];
	var second:Array<Array<Int>> = [shared, [3]];
	first[0].push(9);
	if (second[0].length != 3 || second[0][2] != 9 || shared[2] != 9)
		return 10;

	// Concrete nested storage keeps its element type through Dynamic and back.
	var back:Array<Array<Int>> = rowsAsDynamic;
	if (back != rows || back[2][0] != 5)
		return 11;
	if (!fails(() -> {
		var wrong:Array<Array<String>> = rowsAsDynamic;
		if (wrong[0][0] == "")
			throw "read an Int as String";
	}, "Array element type mismatch"))
		return 12;

	// Arrays of arrays match exactly across Dynamic, as arrays of any other element do.
	if (!fails(() -> {
		var anyRows:Array<Array<Dynamic>> = rowsAsDynamic;
		anyRows.push(["z"]);
	}, "Array element type mismatch"))
		return 13;
	return 42;
}

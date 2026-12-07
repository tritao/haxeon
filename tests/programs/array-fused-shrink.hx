function shrinkInts(values:Array<Int>):Int {
	while (values.length > 1)
		values.pop();
	return 1;
}

function shrinkFloats(values:Array<Float>):Float {
	while (values.length > 1)
		values.pop();
	return 1.0;
}

function main():Int {
	var ints = [17, 25], intAlias = ints;
	var floats = [17.5, 24.5], floatAlias = floats;
	var total = ints[1], live = floats[1];
	shrinkInts(intAlias);
	shrinkFloats(floatAlias);
	var caught = 0;
	try {
		#if eval
		if (1 >= ints.length)
			throw "Array index out of bounds";
		#end
		total += ints[1];
	} catch (_:Dynamic) {
		total += ints[0];
		caught++;
	}
	try {
		#if eval
		if (1 >= floats.length)
			throw "Array index out of bounds";
		#end
		live += floats[1];
	} catch (_:Dynamic) {
		live += floats[0];
		caught++;
	}
	if (total != 42 || live != 42.0 || caught != 2)
		return 1;
	// A callee that shrinks the array under a compound write makes the write throw (ADR 0031), on every target alike.
	var small = [1, 2, 3];
	var position = small.length - 1;
	var raised = false;
	try {
		small[position] += shrinkInts(small);
	} catch (error:Dynamic) {
		raised = true;
	}
	if (!raised || small[0] != 1 || small.length != 1)
		return 2;
	return 42;
}

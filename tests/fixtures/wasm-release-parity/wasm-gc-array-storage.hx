// Release Wasm GC loads an array's storage once before a loop (`WasmGcArrayStorageHoisting`). Each function here reads an
// array in a loop, most after something in the loop gave it other storage, and must see the storage it has by then.

@:hlNative("std", "sys_exit")
extern function exit(code:Int):Void;

class Item {
	public var weight:Int;

	public function new(weight:Int)
		this.weight = weight;
}

/** Nothing replaces storage here. */
function sumFloats(values:Array<Float>, scale:Array<Float>):Float {
	var total = 0.0;
	for (i in 0...values.length) {
		total += values[i] * scale[i];
		values[i] = total;
	}
	return total;
}

function pushWhileReading(values:Array<Int>):Int {
	var total = 0;
	for (i in 0...40) {
		values.push(i);
		total += values[values.length - 1] + values[0];
		values[0] = i;
	}
	return total;
}

function grow(values:Array<Int>, value:Int):Void
	values.push(value);

function growThroughCall(values:Array<Int>):Int {
	var total = 0;
	for (i in 0...40) {
		grow(values, i);
		total += values[values.length - 1];
	}
	return total;
}

function growThroughAlias(values:Array<Int>, alias:Array<Int>):Int {
	var total = 0;
	for (i in 0...40) {
		alias.push(i);
		total += values[values.length - 1];
	}
	return total;
}

function growThroughClosure(values:Array<Int>, add:Int->Void):Int {
	var total = 0;
	for (i in 0...40) {
		add(i);
		total += values[values.length - 1];
	}
	return total;
}

function otherArrayEachTime(first:Array<Int>, second:Array<Int>):Int {
	var total = 0, current = first;
	for (i in 0...9) {
		total = total * 3 + current[1];
		current = i % 2 == 0 ? second : first;
	}
	return total;
}

/** Pushes, which may move the storage, and then fails. */
function growThenFail(values:Array<Int>, value:Int):Void {
	values.push(value);
	values[values.length + 1] = 0;
}

function growAndCatchInLoop(values:Array<Int>):Int {
	var total = 0;
	for (i in 0...40) {
		try {
			growThenFail(values, i);
		} catch (error:Dynamic) {
			total++;
		}
		total += values[values.length - 1];
	}
	return total;
}

/** The arm that grows the array only leaves the loop, and reads it after growing. */
function growOnTheWayOut(values:Array<Int>):Int {
	var total = 0, i = 0;
	while (i < 100) {
		if (i == 7) {
			for (j in 0...20)
				values.push(j);
			total += values[values.length - 1];
			break;
		}
		total += values[i % values.length];
		i++;
	}
	return total;
}

/** The inner loop's storage is loaded again each time the outer loop has grown the array. */
function growBetweenLoops(values:Array<Int>):Int {
	var total = 0;
	for (i in 0...20) {
		values.push(i);
		for (j in 0...values.length)
			total += values[j];
	}
	return total;
}

function mixedElements(ints:Array<Int>, flags:Array<Bool>, items:Array<Item>, anything:Array<Dynamic>):Int {
	var total = 0;
	for (i in 0...ints.length) {
		if (flags[i])
			total += ints[i] * items[i].weight;
		ints[i] = ints[i] + 1;
		items[i].weight++;
		var value:Int = anything[i];
		total += value;
		anything[i] = ints[i];
	}
	return total;
}

function throughDynamic(values:Array<Int>):Int {
	var erased:Dynamic = values;
	var total = 0;
	for (i in 0...values.length) {
		erased[i] = i * 2;
		total += values[i];
	}
	return total;
}

function readPastEnd(values:Array<Float>):Float {
	var total = 0.0;
	try {
		for (i in 0...values.length + 1)
			total += values[i];
	} catch (error:Dynamic) {
		return total + 1000;
	}
	return total;
}

function writePastEnd(values:Array<Int>):Int {
	try {
		for (i in 0...values.length + 1)
			values[i] = i + 1;
	} catch (error:Dynamic) {
		return values[values.length - 1] + 1000;
	}
	return 0;
}

/** A loop that never reads an array it was not given. */
@:nullSafety(Off)
function neverRead(values:Null<Array<Float>>, count:Int, read:Bool):Float {
	var total = 0.0;
	for (i in 0...count) {
		total += 1;
		if (read)
			total += values[i];
	}
	return total;
}

function ascending(count:Int):Array<Int> {
	var result = new Array<Int>();
	for (i in 0...count)
		result.push(i);
	return result;
}

function main():Void {
	println(sumFloats([1.5, 2.0, 3.0], [2.0, 0.5, 4.0]));
	println(pushWhileReading([1]));
	println(growThroughCall([1]));
	var shared = [1];
	println(growThroughAlias(shared, shared));
	var captured = [1];
	println(growThroughClosure(captured, value -> captured.push(value)));
	println(otherArrayEachTime([1, 2], [3, 5]));
	println(growAndCatchInLoop([1]));
	println(growOnTheWayOut([4, 5, 6]));
	println(growBetweenLoops([1]));
	var ints = [1, 2, 3];
	println(mixedElements(ints, [true, false, true], [new Item(2), new Item(3), new Item(4)], [10, 20, 30]));
	println(ints[2]);
	println(throughDynamic(ascending(12)));
	println(readPastEnd([1.0, 2.0]));
	println(writePastEnd([0, 0, 0]));
	println(neverRead(null, 0, true));
	println(neverRead(null, 5, false));
	exit(42);
}

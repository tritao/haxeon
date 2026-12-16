// A write stays inside the array, as a read does (ADR 0031): at a negative index, at the length or past it, it throws and the
// array keeps its length and elements, for every element type and through an alias, a Dynamic view or a Dynamic value.
// `push` and `resize` lengthen an array.
struct Point {
	public final x:Int;

	public function new(x:Int)
		this.x = x;
}

class Shrinking {
	public static function empty(values:Array<Int>):Int {
		values.truncate(0);
		return 1;
	}
}

/** Whether `write` throws a value: code that keeps the first failure and rethrows it while non-null must see it. */
function throws(write:() -> Void):Bool {
	try {
		write();
	} catch (error:Dynamic) {
		return error != null;
	}
	return false;
}

function main():Int {
	var ints = [1, 2], floats = [1.5], strings = ["a"], points = [new Point(1)];
	var intAlias = ints, floatAlias = floats;
	if (!throws(() -> ints[2] = 3) || !throws(() -> ints[50] = 3) || !throws(() -> ints[-1] = 3))
		return 1;
	if (ints.length != 2 || intAlias.length != 2 || ints[1] != 2)
		return 2;
	if (!throws(() -> floats[1] = 2.5) || floatAlias.length != 1 || floats[0] != 1.5)
		return 3;
	if (!throws(() -> strings[1] = "b") || strings.length != 1 || strings[0] != "a")
		return 4;
	if (!throws(() -> points[1] = new Point(2)) || points.length != 1 || points[0].x != 1)
		return 5;
	var view:Array<Dynamic> = cast ints;
	if (!throws(() -> view[2] = 3) || ints.length != 2)
		return 6;
	// A Dynamic value holding the array writes through the runtime's index store, which checks the index as well.
	var held:Dynamic = ints;
	if (!throws(() -> held[2] = 3) || !throws(() -> held[-1] = 3) || ints.length != 2)
		return 9;
	// A compound write tests again after the call in it: one that removed the element makes the write throw.
	var small = [1, 2, 3];
	if (!throws(() -> small[2] += Shrinking.empty(small)) || small.length != 0)
		return 7;
	// In range, every form writes.
	ints[1] = 40;
	floats[0] = 2.5;
	strings[0] = "b";
	points[0] = new Point(2);
	view[0] = 2;
	ints.push(3);
	if (ints[0] + ints[1] != 42 || ints.length != 3 || floats[0] != 2.5 || strings[0] != "b" || points[0].x != 2)
		return 8;
	return 42;
}

// std.collections.ReadonlyArray: an array seen only to read, without a copy.
import std.RuntimeError;
import std.RuntimeErrorKind;
import std.collections.ReadonlyArray;

struct Point {
	public var x:Int;
	public var y:Int;
}

class Path {
	final points:Array<Point> = [];

	public function new() {}

	public function add(point:Point):Void
		points.push(point);

	public function view():ReadonlyArray<Point>
		return points;
}

function total(values:ReadonlyArray<Int>):Int {
	var result = 0;
	for (value in values)
		result += value;
	return result;
}

function lengthOf<T>(values:ReadonlyArray<T>):Int
	return values.length;

function main():Int {
	final values = [3, 1, 4, 1, 5];
	final view:ReadonlyArray<Int> = values;
	if (view.length != 5 || view[2] != 4 || view.get(4) != 5 || view.isEmpty() || total(values) != 14
		|| total([1, 2]) != 3)
		return 1;
	// It is the array, not a copy.
	values.push(9);
	values[0] = 2;
	if (view.length != 6 || view[0] != 2 || ReadonlyArray.fromArray(values)[5] != 9 || lengthOf(view) != 6
		|| lengthOf(values) != 6 || lengthOf(["a"]) != 1)
		return 2;
	if (view.indexOf(1) != 1 || view.lastIndexOf(1) != 3 || view.indexOf(7) != -1 || !view.contains(9)
		|| view.contains(7))
		return 3;
	// What makes an array makes one of its own.
	final copied = view.copy();
	copied[0] = 100;
	final sliced = view.slice(1, 3);
	sliced[0] = 100;
	if (values[0] != 2 || values[1] != 1 || view.slice(-2).join(",") != "5,9" || sliced.length != 2)
		return 4;
	final more:ReadonlyArray<Int> = [7];
	if (view.concat(more).join(",") != "2,1,4,1,5,9,7" || view.concat([8]).length != 7 || values.length != 6)
		return 5;
	if (view.join("-") != "2-1-4-1-5-9" || view.map(value -> value * 0.5)[2] != 2.0
		|| view.filter(value -> value > 3).join(",") != "4,5,9" || view.toString() != "[2,1,4,1,5,9]")
		return 6;
	if (!view.any(value -> value == 9) || view.all(value -> value > 1) || view.count(value -> value == 1) != 2
		|| view.find(value -> value > 2) != 4 || view.findIndex(value -> value > 2) != 2
		|| view.fold(0, (sum, value) -> sum + value) != 22 || view.flatMap(value -> [value, value]).length != 12)
		return 7;
	if (!view.exists(value -> value == 9) || view.exists(value -> value > 9) || view.indexOf(1, 2) != 3
		|| view.indexOf(1, -2) != -1 || view.indexOf(2, -99) != 0 || view.indexOf(9, 6) != -1
		|| view.lastIndexOf(1, 2) != 1)
		return 13;
	var walked = 0;
	for (index => value in view)
		walked += index * value;
	if (walked != 1 + 8 + 3 + 20 + 45 || [for (value in view) if (value > 4) value].length != 2
		|| [for (index => value in view) value => index].get(9) != 5)
		return 8;
	final iterator = view.iterator(), entries = view.keyValueIterator();
	iterator.next();
	entries.next();
	if (iterator.next() != 1 || entries.next().key != 1)
		return 9;
	var thrown = false;
	try {
		view[6];
	} catch (error:RuntimeError) {
		thrown = error.kind == RuntimeErrorKind.IndexOutOfBounds;
	}
	if (!thrown)
		return 10;
	final path = new Path(), points = path.view();
	path.add(Point(1, 2));
	path.add(Point(3, 4));
	if (points.length != 2 || points[1].y != 4 || points.asSpan()[0].x != 1 || points.subspan(1, 1)[0].x != 3)
		return 11;
	final none:ReadonlyArray<String> = [], floats:ReadonlyArray<Float> = [1, 2.5];
	final maybe:Null<ReadonlyArray<Int>> = values;
	if (!none.isEmpty() || none.asSpan().length != 0 || floats[0] + floats[1] != 3.5 || maybe == null
		|| maybe.length != 6)
		return 12;
	return 42;
}

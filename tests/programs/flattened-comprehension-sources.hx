// A nested `for` of an array comprehension adds its elements one by one whatever it loops over: an array's indices and
// elements, a class's own iterator and a span, each of which is typed as a block around its loop.
import std.collections.Span;

class Countdown {
	var left:Int;

	public function new(from:Int)
		left = from;

	public function hasNext():Bool
		return left > 0;

	public function next():Int
		return left--;
}

function main():Int {
	final values = [1, 2, 3];
	if ([for (x in values) for (index => y in values) x * y + index].join(",") != "1,3,5,2,5,8,3,7,11")
		return 1;
	if ([for (x in values) for (y in new Countdown(x)) x * 10 + y].join(",") != "11,22,21,33,32,31")
		return 2;
	if ([for (x in values) for (y in Span.of(values, 1)) x * y].join(",") != "2,3,4,6,6,9")
		return 3;
	if ([for (x in values) if (x != 2) for (y in Span.of(values, 1)) if (y != x) x * y].join(",") != "2,3,6")
		return 4;
	// The spans are made from offsets: a span is a borrowed view, which an array cannot hold.
	if ([for (part in [{from: 2, count: 1}, {from: 0, count: 2}]) for (y in Span.of(values, part.from, part.count))
		for (index => z in values) y
		+ z * index]
		.join(",") != "3,5,9,1,3,7,2,4,8")
		return 5;
	// A block whose value is an array of its own is one element, not a nested `for`.
	final rows:Array<Array<Int>> = [for (x in values) {
		final row = [for (y in Span.of(values)) x * y];
		row;
	}];
	if (rows.length != 3 || rows[2].join(",") != "3,6,9")
		return 6;
	final loose:Array<Dynamic> = [for (x in values) {
		final row:Array<Dynamic> = [x, x];
		row;
	}];
	if (loose.length != 3)
		return 7;
	return 42;
}

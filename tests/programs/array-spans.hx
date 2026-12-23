// std.collections.Span and ReadonlySpan: views of part of an array, whose reads, writes, slices and loops allocate nothing.
import std.RuntimeError;
import std.RuntimeErrorKind;
import std.collections.ReadonlyArray;
import std.collections.ReadonlySpan;
import std.collections.Span;

struct Vec2 {
	public var x:Float;
	public var y:Float;
}

/** A struct with a reference, which an array stores apart from its numbers. */
struct Named {
	public var name:String;
	public var weight:Float;
}

class Animal {
	public final legs:Int;

	public function new(legs:Int)
		this.legs = legs;
}

class Bird extends Animal {
	public function new()
		super(2);
}

class Holder {
	public var span:Span<Float>;
	public var maybe:Null<ReadonlySpan<Float>> = null;

	public function new(span:Span<Float>)
		this.span = span;
}

/** Whether `action` throws the error of an index or range out of bounds. */
function outOfBounds(action:() -> Void):Bool {
	try {
		action();
	} catch (error:RuntimeError) {
		return error.kind == RuntimeErrorKind.IndexOutOfBounds;
	}
	return false;
}

function text<T>(span:ReadonlySpan<T>):String
	return span.toArray().join(",");

function sum(values:ReadonlySpan<Float>):Float {
	var total = 0.0;
	for (value in values)
		total += value;
	return total;
}

function sumBy<T>(values:ReadonlySpan<T>, weigh:T->Float):Float {
	var total = 0.0;
	for (index in 0...values.length)
		total += weigh(values[index]);
	return total;
}

/** What a hot loop does with spans, in every element representation. The Wasm parity suite counts its allocations too. */
class SpanCensus {
	static var floats:Array<Float> = [];
	static var ints:Array<Int> = [];
	static var words:Array<String> = [];
	static var points:Array<Vec2> = [];
	static var names:Array<Named> = [];

	public static function prepare(n:Int):Void {
		floats = [for (index in 0...n) index * 0.5];
		ints = [for (index in 0...n) index];
		words = [for (_ in 0...n) "ab"];
		points = [for (index in 0...n) Vec2(index, 1.0)];
		names = [for (_ in 0...n) Named("n", 2.0)];
		ReadonlySpan.empty<Float>();
		// The first use of a function that captures nothing makes it, on wasm-gc.
		queries();
	}

	/** The queries, with functions that capture nothing, on spans that are also passed to a function. */
	static function queries():Bool {
		final n = ints.length,
			whole = Span.of(ints),
			some = ReadonlySpan.of(ints, 1),
			path = Span.of(points, 1),
			named = ReadonlySpan.of(names),
			readonlyInts:ReadonlyArray<Int> = ints,
			part = ReadonlySpan.of(floats, 1);
		return some.contains(n - 1) && !some.contains(0) && whole.indexOf(3) == 3 && some.lastIndexOf(3) == 2
			&& some.exists(value -> value == 3) && !whole.any(value -> value < 0) && some.all(value -> value > 0)
			&& whole.count(value -> value < 4) == 4 && some.findIndex(value -> value == 3) == 2
			&& whole.fold(0, (total, value) -> total + value) == n * (n - 1) >> 1
			&& path.exists(point -> point.y != 0) && path.all(point -> point.x != 0)
			&& path.find(point -> point.x == 0) == null
			&& named.count(each -> each.weight == 2.0) == n && ReadonlySpan.of(words).indexOf("ab", 2) == 2
			&& readonlyInts.exists(value -> value == 3) && !readonlyInts.exists(value -> value < 0)
			&& readonlyInts.indexOf(3) == 3 && readonlyInts.indexOf(3, 4) == -1 && readonlyInts.contains(3)
			&& sum(part) != -1 && part.indexOf(-1) == -1 && part.count(value -> value < 0) == 0;
	}

	public static function perform():Int {
		final n = ints.length, all = Span.of(floats);
		var total = 0.0;
		// Slices of slices, passed as read-only arguments.
		for (start in 0...n - 4)
			total += sum(all.slice(start, 4).slice(1));
		if (total <= 0)
			return 1;
		var count = 0;
		for (value in Span.of(ints, 1))
			count += value;
		if (count != n * (n - 1) >> 1)
			return 2;
		var letters = 0;
		for (word in ReadonlySpan.of(words, 2, 3))
			letters += word.length;
		if (letters != 6)
			return 3;
		final path = Span.of(points, 1);
		for (index in 0...path.length)
			path[index] = Vec2(1.0, path[index].y);
		var width = 0.0;
		for (point in path)
			width += point.x * point.y;
		if (width != n - 1)
			return 4;
		var weight = 0.0;
		for (named in Span.of(names))
			weight += named.weight + named.name.length;
		if (weight != n * 3)
			return 5;
		all.fill(1.5);
		all.slice(0, 2).copyFrom(all.slice(2, 2));
		path.fill(Vec2(2.0, 3.0));
		path.slice(1).copyFrom(path.slice(0, path.length - 1));
		if (sum(all) != n * 1.5 || path[0].y != 3.0)
			return 6;
		if (!queries())
			return 9;
		final view:ReadonlyArray<Float> = floats;
		if (sum(view.asSpan()) != sum(view.subspan(0, n)) || sum(ReadonlySpan.empty()) != 0)
			return 7;
		var viewed = 0.0;
		for (value in view)
			viewed += value;
		for (index => value in view)
			viewed += value * 0 + index * 0;
		return viewed == n * 1.5 ? 42 : 8;
	}
}

function testViews():Int {
	final values = [10, 20, 30, 40, 50];
	final all = Span.of(values), tail = Span.of(values, 3), middle = Span.of(values, 1, 3);
	if (all.length != 5 || tail.length != 2 || middle.length != 3 || text(all) != "10,20,30,40,50"
		|| text(tail) != "40,50"
		|| text(middle) != "20,30,40")
		return 1;
	if (middle.get(0) != 20 || middle[2] != 40 || all.isEmpty() || !all.slice(5).isEmpty()
		|| !Span.of(values, 5).isEmpty())
		return 2;
	if (text(middle.slice(1)) != "30,40" || text(middle.slice(1, 1)) != "30"
		|| text(all.slice(1).slice(1, 3).slice(2)) != "50")
		return 3;
	// Writes show in the array, and the array's in the span.
	middle[0] = 21;
	if (middle.set(1, 31) != 31 || values.join(",") != "10,21,31,40,50")
		return 4;
	values[3] = 41;
	if (middle[2] != 41)
		return 5;
	middle[0] += 4;
	middle[0]++;
	if (values[1] != 26)
		return 6;
	// A copy of a span is another view of the same elements; `toArray` makes elements of its own.
	final same = middle, copied = middle.toArray();
	same[2] = 42;
	if (values[3] != 42 || copied[2] != 41)
		return 7;
	copied[0] = 0;
	if (values[1] != 26)
		return 8;
	// Growing the array leaves the span as it is. An element the array no longer has throws.
	values.push(60);
	if (all.length != 5)
		return 9;
	values.truncate(2);
	if (all[1] != 26 || !outOfBounds(() -> all[4]))
		return 10;
	return 0;
}

function testBounds():Int {
	final values = [1, 2, 3, 4], span = Span.of(values, 1, 2), readonly = span.asReadonly();
	final failures = [
		outOfBounds(() -> span[-1]),
		outOfBounds(() -> span[2]),
		outOfBounds(() -> span.get(2)),
		outOfBounds(() -> span[2] = 9),
		outOfBounds(() -> span.set(-1, 9)),
		outOfBounds(() -> readonly[-1]),
		outOfBounds(() -> readonly.get(2)),
		outOfBounds(() -> Span.of(values, -1)),
		outOfBounds(() -> Span.of(values, 5)),
		outOfBounds(() -> Span.of(values, 0, 5)),
		outOfBounds(() -> Span.of(values, 3, 2)),
		outOfBounds(() -> Span.of(values, 1, -1)),
		// The sum of these overflows.
		outOfBounds(() -> Span.of(values, 2, 2147483647)),
		outOfBounds(() -> Span.of(values, 2147483647, 2)),
		outOfBounds(() -> ReadonlySpan.of(values, 3, 2)),
		outOfBounds(() -> ReadonlySpan.of(values, -1)),
		// A slice is held to its span, not to the array.
		outOfBounds(() -> span.slice(0, 3)),
		outOfBounds(() -> span.slice(3)),
		outOfBounds(() -> span.slice(-1)),
		outOfBounds(() -> span.slice(1, 2147483647)),
		outOfBounds(() -> readonly.slice(1, 2)),
		outOfBounds(() -> ReadonlySpan.empty<Int>().get(0)),
		outOfBounds(() -> span.copyFrom(Span.of(values, 0, 3)))
	];
	for (index => failed in failures)
		if (!failed)
			return index + 1;
	return values.join(",") == "1,2,3,4" ? 0 : 100;
}

function testFillAndCopy():Int {
	final values = [1, 2, 3, 4, 5, 6];
	Span.of(values, 1, 2).fill(9);
	Span.of(values, 6).fill(7);
	if (values.join(",") != "1,9,9,4,5,6")
		return 1;
	Span.of(values).copyFrom(ReadonlySpan.of([7, 8]));
	if (values.join(",") != "7,8,9,4,5,6")
		return 2;
	// Overlapping copies, towards the start, towards the end and onto itself.
	final numbers = [1, 2, 3, 4, 5];
	Span.of(numbers, 0, 4).copyFrom(Span.of(numbers, 1, 4));
	if (numbers.join(",") != "2,3,4,5,5")
		return 3;
	Span.of(numbers, 1, 4).copyFrom(Span.of(numbers, 0, 4));
	if (numbers.join(",") != "2,2,3,4,5")
		return 4;
	Span.of(numbers).copyFrom(Span.of(numbers));
	Span.of(numbers).copyFrom(ReadonlySpan.empty());
	return numbers.join(",") == "2,2,3,4,5" ? 0 : 5;
}

function testElementTypes():Int {
	final floats = [0.5, 1.5, 2.5], part = Span.of(floats, 1);
	// An Int is stored as the Float the span holds.
	part[0] = 9;
	part.set(1, 3);
	part.fill(4);
	if (floats[1] / 8 != 0.5 || sum(part) != 8.0 || sumBy(part.asReadonly(), value -> value * 2) != 16.0)
		return 1;
	final words = Span.of(["a", "b", "c"]);
	words[1] = "z";
	if (text(words) != "a,z,c")
		return 2;
	final optional:Span<Null<String>> = Span.of([null, "b"]);
	optional[1] = null;
	if (optional[0] != null || optional[1] != null)
		return 3;
	final flags = Span.of([true, false, true], 1);
	if (flags[0] || !flags[1])
		return 4;
	// A struct read is a copy; storing it back writes the array.
	final points = [Vec2(1.0, 2.0), Vec2(3.0, 4.0)], corners = Span.of(points);
	var corner = corners[1];
	corner.x = 30.0;
	if (points[1].x != 3.0)
		return 5;
	corners[1] = corner;
	corner.x = 0.0;
	if (corner.x != 0.0 || points[1].x != 30.0 || sumBy(corners.asReadonly(), point -> point.y) != 6.0)
		return 6;
	final named = [Named("a", 1.0), Named("b", 2.0)];
	Span.of(named, 1).fill(Named("c", 3.0));
	if (named[1].name != "c" || named[0].name != "a")
		return 7;
	// A span of a class takes a subclass's instance.
	final animals = Span.of([new Animal(4), new Animal(6)]);
	animals[1] = new Bird();
	if (animals[0].legs != 4 || animals[1].legs != 2)
		return 8;
	final small:Array<UInt8> = [250, 2];
	final bytes = Span.of(small);
	bytes[1] = 7;
	return bytes[0] == 250 && small[1] == 7 ? 0 : 9;
}

function testReadonly():Int {
	final values = [1.0, 2.0, 3.0], span = Span.of(values, 1);
	final implicit:ReadonlySpan<Float> = span, named = ReadonlySpan.fromSpan(span);
	if (implicit[0] != 2.0 || named.length != 2 || sum(span) != 5.0)
		return 1;
	span[0] = 7.0;
	if (implicit[0] != 7.0 || text(named.slice(1)) != "3" || named.toArray().length != 2)
		return 2;
	final none:ReadonlySpan<Float> = ReadonlySpan.empty();
	if (!none.isEmpty() || none.length != 0 || sum(none) != 0 || none.toArray().length != 0)
		return 3;
	// In fields, options and arrays.
	final holder = new Holder(span);
	holder.span = holder.span.slice(1);
	holder.span[0] = 8.0;
	holder.maybe = holder.span;
	final maybe = holder.maybe;
	if (values[2] != 8.0 || maybe == null || maybe[0] != 8.0)
		return 4;
	final spans = [Span.of(values, 0, 1), Span.of(values, 1)];
	return spans[1].length == 2 && spans[0][0] == 1.0 ? 0 : 5;
}

function testLoops():Int {
	final span = Span.of([1, 2, 3, 4, 5, 6], 1, 4);
	if ([for (value in span) value * 2].join(",") != "4,6,8,10"
		|| [for (value in span) if (value % 2 == 0) value].length != 2)
		return 1;
	final squares = [for (value in span) if (value > 2) value => value * value];
	if (squares.get(5) != 25 || squares.exists(2))
		return 2;
	// Each step has a variable of its own, and `break` and `continue` are the loop's.
	final reads:Array<Void->Int> = [];
	for (value in span) {
		if (value == 3)
			continue;
		if (value == 5)
			break;
		reads.push(() -> value);
	}
	if ([for (read in reads) read()].join(",") != "2,4")
		return 3;
	var pairs = 0;
	for (value in span)
		for (value in span.slice(value - 2))
			pairs += value;
	if (pairs != 14 + 12 + 9 + 5)
		return 4;
	// The iterator itself, for what takes one.
	final iterator = span.iterator();
	iterator.next();
	if ([for (value in iterator) value].join(",") != "3,4,5"
		|| span.asReadonly().iterator().fold(0, (a, b) -> a + b) != 14)
		return 5;
	// The loop evaluates what it walks once.
	var made = 0;
	function make():Span<Int> {
		made++;
		return span;
	}
	for (_ in make()) {}
	return made == 1 ? 0 : 6;
}

/** The queries of an array, on part of one: indices count from the span's start, and what lies outside it is not seen. */
function testQueries():Int {
	final values = [7, 1, 2, 3, 2, 7], span = Span.of(values, 1, 4), view = span.asReadonly();
	if (!view.contains(3) || view.contains(7) || !span.contains(2) || span.contains(7))
		return 1;
	if (view.indexOf(2) != 1 || view.indexOf(7) != -1 || view.indexOf(2, 2) != 3 || view.indexOf(2, -1) != 3
		|| view.indexOf(1, -99) != 0 || view.indexOf(2, 4) != -1 || span.indexOf(2, 2) != 3)
		return 2;
	if (view.lastIndexOf(2) != 3 || view.lastIndexOf(7) != -1 || view.lastIndexOf(2, 2) != 1
		|| view.lastIndexOf(2, -2) != 1 || view.lastIndexOf(2, 99) != 3 || view.lastIndexOf(2, -99) != -1
		|| span.lastIndexOf(2, 2) != 1)
		return 3;
	if (!view.any(value -> value == 3) || view.any(value -> value == 7) || !view.exists(value -> value == 3)
		|| view.exists(value -> value == 7) || !span.exists(value -> value == 3) || span.any(value -> value == 7))
		return 4;
	if (!view.all(value -> value < 7) || view.all(value -> value > 1) || !span.all(value -> value < 7)
		|| view.count(value -> value == 2) != 2 || span.count(value -> value == 7) != 0)
		return 5;
	if (view.find(value -> value > 1) != 2 || view.find(value -> value == 7) != null
		|| span.find(value -> value > 2) != 3
		|| view.findIndex(value -> value == 3) != 2 || span.findIndex(value -> value == 7) != -1)
		return 6;
	if (view.filter(value -> value != 2).join(",") != "1,3" || span.filter(value -> value == 2).length != 2
		|| view.map(value -> value * 0.5)[2] != 1.5 || span.map(value -> 'n$value').join(",") != "n1,n2,n3,n2"
		|| view.fold(10, (sum, value) -> sum + value) != 18 || span.fold("", (text, value) -> text + value) != "1232")
		return 7;
	// They stop at the element that decides.
	var asked = 0;
	view.exists(value -> {
		asked++;
		value == 2;
	});
	view.all(value -> {
		asked++;
		value == 1;
	});
	if (asked != 4)
		return 8;
	final none:ReadonlySpan<Int> = ReadonlySpan.empty();
	if (none.contains(0) || none.exists(_ -> true) || !none.all(_ -> false) || none.indexOf(0) != -1
		|| none.lastIndexOf(0) != -1 || none.find(_ -> true) != null || none.filter(_ -> true).length != 0)
		return 9;
	// Strings compare by value, objects by identity; a struct found is a copy.
	final words = ReadonlySpan.of(["a", "b" + "c", "d"], 1);
	if (words.indexOf("bc") != 0 || words.contains("a") || words.find(word -> word > "c") != "d")
		return 10;
	final animals = [new Animal(4), new Animal(4)], last = ReadonlySpan.of(animals, 1);
	if (last.contains(animals[0]) || last.indexOf(animals[1]) != 0)
		return 11;
	final points = [Vec2(1.0, 2.0), Vec2(3.0, 4.0)];
	var found = Span.of(points).find(point -> point.x > 2);
	if (found == null || found.y != 4.0 || !ReadonlySpan.of(points).exists(point -> point.y == 2.0))
		return 12;
	found.x = 9.0;
	return points[1].x == 3.0 ? 0 : 13;
}

function testAllocations():Int {
	SpanCensus.prepare(64);
	final result = SpanCensus.perform();
	if (result != 42)
		return result;
	#if !wasm
	final before = std.memory.Collector.allocatedBytes();
	SpanCensus.perform();
	final allocated = std.memory.Collector.allocatedBytes() - before;
	if (allocated != 0) {
		println('spans allocated $allocated bytes');
		return 50;
	}
	#end
	return 0;
}

function main():Int {
	final failures = [
		testViews(),
		testBounds(),
		testFillAndCopy(),
		testElementTypes(),
		testReadonly(),
		testLoops(),
		testQueries(),
		testAllocations()
	];
	for (index => failure in failures)
		if (failure != 0) {
			#if !wasm
			println('group $index: check $failure');
			#end
			return index + 1;
		}
	return 42;
}

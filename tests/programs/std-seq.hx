import std.iter.Seq;

// std.iter.Seq: push-based lazy sequence pipelines with short-circuiting.
class BoxIterable<T> {
	final items:Array<T>;

	public function new(items:Array<T>) {
		this.items = items;
	}

	public function iterator():Iterator<T>
		return items.iterator();
}

function main():Int {
	var r = testConstructors();
	if (r != 0)
		return r;
	r = testIntermediates();
	if (r != 0)
		return r;
	r = testTerminals();
	if (r != 0)
		return r;
	r = testLazinessAndShortCircuit();
	if (r != 0)
		return r;
	return 42;
}

function throws(action:Void->Void):Bool {
	try
		action()
	catch (_:Exception)
		return true;
	return false;
}

function arrayEqInt(a:Array<Int>, b:Array<Int>):Bool {
	if (a.length != b.length)
		return false;
	for (i in 0...a.length)
		if (a[i] != b[i])
			return false;
	return true;
}

function arrayEqStr(a:Array<String>, b:Array<String>):Bool {
	if (a.length != b.length)
		return false;
	for (i in 0...a.length)
		if (a[i] != b[i])
			return false;
	return true;
}

function testConstructors():Int {
	// Seq.from (repeatable)
	var s = Seq.from([1, 2, 3]);
	if (!arrayEqInt(s.toArray(), [1, 2, 3]))
		return 1;
	if (!arrayEqInt(s.toArray(), [1, 2, 3]))
		return 2;

	// Seq.fromIterable (repeatable)
	var box = new BoxIterable(["a", "b", "c"]);
	var si = Seq.fromIterable(box);
	if (!arrayEqStr(si.toArray(), ["a", "b", "c"]))
		return 3;
	if (!arrayEqStr(si.toArray(), ["a", "b", "c"]))
		return 4;

	// Seq.fromIterator (single-pass)
	var raw = [10, 20, 30];
	var sit = Seq.fromIterator(raw.iterator());
	if (!arrayEqInt(sit.toArray(), [10, 20, 30]))
		return 5;
	if (sit.toArray().length != 0)
		return 6;

	// Seq.range: positive, step, negative, empty, invalid step
	if (!arrayEqInt(Seq.range(0, 5).toArray(), [0, 1, 2, 3, 4]))
		return 7;
	if (!arrayEqInt(Seq.range(1, 10, 3).toArray(), [1, 4, 7]))
		return 8;
	if (!arrayEqInt(Seq.range(5, 0, -2).toArray(), [5, 3, 1]))
		return 9;
	if (Seq.range(5, 5).toArray().length != 0)
		return 10;
	if (Seq.range(5, 2, 1).toArray().length != 0)
		return 11;
	if (Seq.range(2, 5, -1).toArray().length != 0)
		return 12;
	if (!throws(() -> Seq.range(0, 5, 0)))
		return 13;

	// Seq.empty and Seq.of
	var emptyInts:Seq<Int> = Seq.empty();
	if (emptyInts.toArray().length != 0)
		return 14;
	if (!arrayEqInt(Seq.of(99).toArray(), [99]))
		return 15;

	return 0;
}

function testIntermediates():Int {
	// map + filter
	var res = Seq.range(1, 10).filter((x) -> x % 2 == 1).map((x) -> x * 10).toArray();
	if (!arrayEqInt(res, [10, 30, 50, 70, 90]))
		return 20;

	// flatMap
	var flat = Seq.from([1, 2, 3]).flatMap((x) -> Seq.range(0, x)).toArray();
	if (!arrayEqInt(flat, [0, 0, 1, 0, 1, 2]))
		return 21;

	// skip + take
	var slice = Seq.range(0, 20).skip(5).take(4).toArray();
	if (!arrayEqInt(slice, [5, 6, 7, 8]))
		return 22;
	if (Seq.range(0, 10).take(0).toArray().length != 0)
		return 23;
	if (Seq.range(0, 10).take(-3).toArray().length != 0)
		return 24;
	if (!arrayEqInt(Seq.range(0, 3).skip(0).toArray(), [0, 1, 2]))
		return 25;
	if (!arrayEqInt(Seq.range(0, 3).skip(-2).toArray(), [0, 1, 2]))
		return 26;
	if (Seq.range(0, 3).skip(10).toArray().length != 0)
		return 27;
	if (!arrayEqInt(Seq.range(0, 3).take(10).toArray(), [0, 1, 2]))
		return 28;

	// takeWhile + skipWhile
	var data = [1, 2, 3, 10, 20, 4, 5];
	if (!arrayEqInt(Seq.from(data).takeWhile((x) -> x < 10).toArray(), [1, 2, 3]))
		return 29;
	if (!arrayEqInt(Seq.from(data).skipWhile((x) -> x < 10).toArray(), [10, 20, 4, 5]))
		return 30;
	if (!arrayEqInt(Seq.from(data).skipWhile((x) -> x < 10).takeWhile((x) -> x >= 10).toArray(), [10, 20]))
		return 31;

	// enumerate
	var enums = Seq.from(["x", "y", "z"]).enumerate().toArray();
	if (enums.length != 3)
		return 32;
	if (enums[0].index != 0 || enums[0].value != "x")
		return 33;
	if (enums[2].index != 2 || enums[2].value != "z")
		return 34;

	// zip
	var zipped = Seq.from([1, 2, 3, 4]).zip(["a", "b"]).toArray();
	if (zipped.length != 2)
		return 35;
	if (zipped[0].left != 1 || zipped[0].right != "a" || zipped[1].left != 2 || zipped[1].right != "b")
		return 36;
	var zippedEmpty = Seq.from([1, 2]).zip(([]:Array<String>)).toArray();
	if (zippedEmpty.length != 0)
		return 37;
	var zippedShorterLeft = Seq.from([7]).zip(["p", "q", "r"]).toArray();
	if (zippedShorterLeft.length != 1 || zippedShorterLeft[0].left != 7 || zippedShorterLeft[0].right != "p")
		return 38;

	return 0;
}

function testTerminals():Int {
	// forEach
	var sum = 0;
	Seq.range(1, 6).forEach((x) -> sum += x);
	if (sum != 15)
		return 40;

	// fold
	var folded = Seq.range(1, 5).fold(100, (acc, x) -> acc + x);
	if (folded != 110)
		return 41;
	var emptyFold = Seq.empty<Int>().fold(7, (acc, x) -> acc + x);
	if (emptyFold != 7)
		return 43;

	// reduce
	var reduced = Seq.from([2, 3, 4]).reduce((a, b) -> a * b);
	if (reduced == null || reduced != 24)
		return 44;
	var singleReduce = Seq.of("only").reduce((a, b) -> a + b);
	if (singleReduce == null || singleReduce != "only")
		return 45;
	var emptyReduce:Null<Int> = Seq.empty<Int>().reduce((a, b) -> a + b);
	if (emptyReduce != null)
		return 46;

	// find
	var found = Seq.range(1, 20).find((x) -> x > 10 && x % 3 == 0);
	if (found == null || found != 12)
		return 47;
	var notFound = Seq.range(1, 5).find((x) -> x > 100);
	if (notFound != null)
		return 48;

	// first
	var firstVal = Seq.range(5, 10).first();
	if (firstVal == null || firstVal != 5)
		return 49;
	var emptyFirst:Null<Int> = Seq.empty<Int>().first();
	if (emptyFirst != null)
		return 50;

	// any & all
	if (!Seq.from([1, 3, 4, 5]).any((x) -> x % 2 == 0))
		return 51;
	if (Seq.from([1, 3, 5]).any((x) -> x % 2 == 0))
		return 52;
	if (Seq.empty<Int>().any((_) -> true))
		return 53;

	if (!Seq.from([2, 4, 6]).all((x) -> x % 2 == 0))
		return 54;
	if (Seq.from([2, 3, 6]).all((x) -> x % 2 == 0))
		return 55;
	if (!Seq.empty<Int>().all((_) -> false))
		return 56;

	// count
	if (Seq.range(0, 10).count() != 10)
		return 57;
	if (Seq.range(0, 10).count((x) -> x % 2 == 0) != 5)
		return 58;
	if (Seq.empty<Int>().count() != 0)
		return 59;

	// groupByString
	var words = ["ant", "apple", "bear", "bat", "cat"];
	var groups = Seq.from(words).groupByString((w) -> {
		var it = w.codePoints();
		return it.hasNext() ? String.fromCharCode(it.next()) : "";
	});
	var aGroup = groups.get("a");
	var bGroup = groups.get("b");
	var cGroup = groups.get("c");
	if (aGroup == null || !arrayEqStr(aGroup, ["ant", "apple"]))
		return 60;
	if (bGroup == null || !arrayEqStr(bGroup, ["bear", "bat"]))
		return 61;
	if (cGroup == null || !arrayEqStr(cGroup, ["cat"]))
		return 62;
	if (groups.get("z") != null)
		return 63;

	return 0;
}

function testLazinessAndShortCircuit():Int {
	// 1. Building pipeline performs zero work until terminal operation runs.
	var visits = 0;
	var pipeline = Seq.range(0, 1000).map((x) -> {
		visits++;
		return x * 2;
	}).filter((x) -> x % 4 == 0);
	if (visits != 0)
		return 70;

	// 2. take(3) stops upstream immediately after 3 matching elements.
	// Elements visited: 0 (emit 0), 1 (skip), 2 (emit 4), 3 (skip), 4 (emit 8) => 5 visits total.
	var taken = pipeline.take(3).toArray();
	if (!arrayEqInt(taken, [0, 4, 8]))
		return 71;
	if (visits != 5)
		return 72;

	// 3. take(0) visits zero elements.
	visits = 0;
	var zeroTaken = pipeline.take(0).toArray();
	if (zeroTaken.length != 0 || visits != 0)
		return 73;

	// 4. first() visits only 1 element.
	visits = 0;
	var f = Seq.range(10, 1000).map((x) -> {
		visits++;
		return x;
	}).first();
	if (f == null || f != 10 || visits != 1)
		return 74;

	// 5. find() stops at first match.
	visits = 0;
	var found = Seq.range(0, 1000).map((x) -> {
		visits++;
		return x;
	}).find((x) -> x == 4);
	if (found == null || found != 4 || visits != 5)
		return 75;

	// 6. any() stops at first true.
	visits = 0;
	var hasMatch = Seq.range(0, 1000).map((x) -> {
		visits++;
		return x;
	}).any((x) -> x == 2);
	if (!hasMatch || visits != 3)
		return 76;

	// 7. all() stops at first false.
	visits = 0;
	var allSmall = Seq.range(0, 1000).map((x) -> {
		visits++;
		return x;
	}).all((x) -> x < 3);
	if (allSmall || visits != 4)
		return 77;

	// 8. takeWhile() stops at first failing element.
	visits = 0;
	var tw = Seq.range(0, 1000).map((x) -> {
		visits++;
		return x;
	}).takeWhile((x) -> x < 3).toArray();
	if (!arrayEqInt(tw, [0, 1, 2]) || visits != 4)
		return 78;

	// 9. flatMap() + take() short-circuits both inner and outer sequences.
	var outerVisits = 0;
	var innerVisits = 0;
	var flatTaken = Seq.range(0, 100).map((x) -> {
		outerVisits++;
		return x;
	}).flatMap((x) -> Seq.range(0, 100).map((y) -> {
		innerVisits++;
		return x * 100 + y;
	})).take(3).toArray();
	if (!arrayEqInt(flatTaken, [0, 1, 2]))
		return 79;
	if (outerVisits != 1 || innerVisits != 3)
		return 80;

	// 10. zip() stops upstream when right array ends.
	visits = 0;
	var z = Seq.range(0, 1000).map((x) -> {
		visits++;
		return x;
	}).zip(["a", "b"]).toArray();
	if (z.length != 2 || visits != 2)
		return 81;

	return 0;
}

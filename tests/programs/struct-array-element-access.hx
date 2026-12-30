import std.Exception;
// Reads and writes of a struct array's elements, which the HashLink backends make inline, checking an element once for the
// accesses of it that follow (docs/design/UNBOXED_STRUCT_ARRAYS.md), and which read one field without copying the element
// (`IrValueArrayProjection`). What must stay true: an element that is a copy keeps its values, a check is made again after anything
// that may shrink the array, an index out of range is an error wherever it is, and references in an element keep what they name alive.

struct Point {
	public var x:Float;
	public var y:Float;
}

struct Box {
	public var min:Point;
	public var max:Point;
	public var area(get, never):Float;

	inline function get_area():Float
		return (max.x - min.x) * (max.y - min.y);

	public function grow(by:Float):Void {
		min.x -= by;
		max.x += by;
	}
}

class Owner {
	public var id:Int;
	public var name:String;

	public function new(id:Int) {
		this.id = id;
		name = "owner" + id;
	}
}

/** A field of every width a lane holds, beside references. */
struct Node {
	public var flag:Bool;
	public var tiny:Int8;
	public var small:UInt16;
	public var word:Int;
	public var single:Float32;
	public var wide:Int64;
	public var box:Box;
	public var label:String;
	public var owner:Owner;
	public var maybe:Null<Point>;

	public var scale(default, set):Float = 0.0;

	public function new(n:Int) {
		flag = n % 2 == 1;
		tiny = cast(-(n & 127));
		small = cast(65535 - n);
		word = -n;
		single = cast(n * 0.5);
		wide = Int64.fromHalves(-n, n * 3);
		box = new Box(new Point(n, n + 1.0), new Point(n + 2.0, n + 4.0));
		label = "node" + n;
		owner = new Owner(n);
		maybe = n % 3 == 0 ? null : new Point(n, -n);
		scale = n;
	}

	function set_scale(value:Float):Float
		return scale = value * 2.0;
}

function nodes(count:Int):Array<Node>
	return [for (n in 0...count) new Node(n)];

/** Whether `body` throws. */
function throws(body:() -> Void):Bool {
	try {
		body();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

@:noInline function fieldsOf(all:Array<Node>, i:Int):Bool {
	var maybe = all[i].maybe;
	return all[i].flag == (i % 2 == 1) && (all[i].tiny:Int) == -(i & 127) && (all[i].small:Int) == 65535 - i
		&& all[i].word == -i && all[i].single == i * 0.5 && all[i].wide == Int64.fromHalves(-i, i * 3)
		&& all[i].box.min.x == i && all[i].box.min.y == i + 1.0 && all[i].box.max.x == i + 2.0
		&& all[i].box.max.y == i + 4.0 && all[i].label == "node" + i && all[i].owner.id == i
		&& all[i].owner.name == "owner" + i && all[i].scale == i * 2.0
		&& (i % 3 == 0 ? maybe == null : maybe != null && maybe.x == i && maybe.y == -i);
}

function readsFields():Int {
	var all = nodes(40);
	for (i in 0...all.length)
		if (!fieldsOf(all, i)) return 1;
	var sum = 0.0;
	for (i in 0...all.length)
		sum += all[i].box.area;
	if (sum != 40 * 6.0) return 2;
	return 0;
}

/** A copy is the value there was when it was made, whatever is written after it; a write through the array is to the element. */
@:noInline function copies(points:Array<Point>, boxes:Array<Box>, i:Int):Int {
	var copy = points[i];
	copy.x = 99.0;
	if (points[i].x != 1.0) return 1;
	points[i].x = 5.0;
	if (points[i].x != 5.0 || copy.x != 99.0 || copy.y != 2.0) return 2;
	final before = points[i];
	points[i].y = 7.0;
	points[i] = new Point(points[i].y, before.x);
	if (before.x != 5.0 || before.y != 2.0) return 3;
	if (points[i].x != 7.0 || points[i].y != 5.0) return 4;
	if (snapshotSum(points, i) != 1210.0) return 9;
	points[i].x = 7.0;
	// The operand on the left is read before the call that changes the element.
	final sum = points[i].x + change(points, i);
	if (sum != 107.0 || points[i].x != 100.0) return 5;
	final corner = boxes[i].max;
	boxes[i].max.x = -1.0;
	if (corner.x != 3.0 || boxes[i].max.x != -1.0 || boxes[i].min.x != 1.0) return 6;
	boxes[i].grow(0.5);
	if (boxes[i].min.x != 0.5 || boxes[i].max.x != -0.5 || corner.x != 3.0) return 7;
	// An element assigned from itself, its fields swapped.
	points[i] = new Point(1.0, 2.0);
	points[i] = new Point(points[i].y, points[i].x);
	return points[i].x == 2.0 && points[i].y == 1.0 ? 0 : 8;
}

/** Every field of the element as it was, though each is read after a write to it. */
@:noInline function snapshotSum(points:Array<Point>, i:Int):Float {
	final was = points[i];
	points[i].x = 1000.0;
	final x = was.x;
	points[i].y = 5.0;
	return x * 100.0 + points[i].x * 0.5 + was.y * 2.0;
}

@:noInline function change(points:Array<Point>, i:Int):Float
	return points[i].x = 100.0;

@:noInline function shrink(all:Array<Point>):Void
	all.pop();

@:noInline function maybeShrink(all:Array<Point>, now:Bool):Void
	if (now) all.pop();

/** What each of these read before it threw. */
var seen = 0.0;

// Each reads an element, shortens the array and uses the element again, which is an error. The array is an argument and nothing
// captures it, so both uses are of one array value, as a backend that checks an element once sees them.

@:noInline function popThenRead(all:Array<Point>, i:Int):Void {
	seen = all[i].x;
	all.pop();
	seen += all[i].x;
}

@:noInline function callThenWrite(all:Array<Point>, i:Int):Void {
	seen = all[i].x;
	shrink(all);
	all[i].x = 9.0;
}

/** The block after the branch starts with what the one before it proved, and must forget it at the call. */
@:noInline function branchThenRead(all:Array<Point>, i:Int):Void {
	if (all[i].x > 0.0) {
		seen = all[i].y;
		shrink(all);
		if (seen > 0.0)
			seen += all[i].y;
	}
}

/** A handler is entered from anywhere in its try, here after the array shrank. */
@:noInline function shrinkInTry(all:Array<Point>, i:Int):Void {
	seen = all[i].x;
	try {
		// In a block of its own, so the one the try begins in ends with the element still there.
		if (seen > 0.0)
			shrink(all);
		throw new Exception("in the try");
	} catch (_:Dynamic) {
		seen += all[i].x;
	}
}

@:noInline function shrinkInLoop(all:Array<Point>, count:Int):Void
	for (i in 0...count) {
		seen += all[i].x;
		maybeShrink(all, i == 1);
	}

@:noInline function truncateThenRead(all:Array<Point>, i:Int):Void {
	all[i] = new Point(3.0, 3.0);
	seen = 3.0;
	all.truncate(i);
	seen += all[i].x;
}

@:noInline function refill(all:Array<Point>, i:Int):Float {
	final old = all[i].x;
	all.truncate(0);
	all.push(new Point(8.0, 8.0));
	all.push(new Point(9.0, 9.0));
	return old * 100.0 + all[i].x;
}

/** Each use after the array shrank is checked again. */
function stale():Int {
	final uses:Array<(Array<Point>) -> Void> = [
		all -> popThenRead(all, 2),
		all -> callThenWrite(all, 2),
		all -> branchThenRead(all, 2),
		all -> shrinkInTry(all, 2),
		all -> shrinkInLoop(all, 3),
		all -> truncateThenRead(all, 2)
	];
	for (index in 0...uses.length) {
		final all = [new Point(1.0, 1.0), new Point(2.0, 2.0), new Point(3.0, 3.0)];
		seen = 0.0;
		if (!throws(() -> uses[index](all)) || seen != 3.0 || all.length != 2) return index + 1;
	}
	// Emptied and filled again: the element is a new one.
	return refill([new Point(1.0, 1.0), new Point(2.0, 2.0)], 1) == 209.0 ? 0 : 9;
}

@:noInline function readX(all:Array<Point>, i:Int):Float
	return all[i].x;

@:noInline function writeX(all:Array<Point>, i:Int):Void
	all[i].x = 1.0;

@:noInline function replace(all:Array<Point>, i:Int):Void
	all[i] = new Point(0.0, 0.0);

/** An element nothing reads the fields of is still one that must be there. */
@:noInline function readNothing(all:Array<Point>, i:Int):Void {
	final unused = all[i];
}

function outOfRange():Int {
	var all = [new Point(1.0, 2.0)], none:Array<Point> = [];
	for (i in [-1, 1, 2, 0x7fffffff, -0x7fffffff]) {
		if (!throws(() -> readX(all, i))) return 1;
		if (!throws(() -> writeX(all, i))) return 2;
		if (!throws(() -> replace(all, i))) return 3;
		if (!throws(() -> readNothing(all, i))) return 4;
	}
	if (!throws(() -> readX(none, 0)) || !throws(() -> replace(none, 0))) return 5;
	return all.length == 1 && none.length == 0 && all[0].x == 1.0 && all[0].y == 2.0 ? 0 : 6;
}

function grows():Int {
	var all:Array<Node> = [];
	for (n in 0...100) {
		all.push(new Node(n));
		// Read what was read before the lanes moved, and what was just pushed.
		if (all[n >> 1].word != -(n >> 1) || all[n].owner.id != n) return 1;
	}
	var copy = all.copy(), middle = all.slice(10, 20);
	all[10].word = 1;
	all[10].label = "changed";
	if (copy[10].word != -10 || middle[0].word != -10 || middle[0].label != "node10" || middle.length != 10) return 2;
	var last = all.pop();
	if (last == null || last.word != -99 || all.length != 99 || !throws(() -> fieldsOf(all, 99))) return 3;
	all.insert(0, new Node(55));
	if (all[0].owner.id != 55 || all[1].owner.id != 0 || all[99].owner.id != 98) return 4;
	all.reverse();
	return all[0].owner.id == 98 && all[99].label == "node55" ? 0 : 5;
}

/** What an element's references name lives as long as the element holds it, through reads, writes and growth. */
function references():Int {
	var all = nodes(200);
	for (i in 0...200)
		if (i % 4 == 0) all[i].owner = new Owner(i + 1000);
	collect();
	for (i in 0...200) all.push(all[i]);
	var garbage = 0;
	for (i in 0...20000) garbage += new Owner(i).name.byteLength();
	collect();
	for (i in 0...400) {
		final n = i % 200, id = n % 4 == 0 ? n + 1000 : n;
		if (all[i].owner.id != id || all[i].owner.name != "owner" + id || all[i].label != "node" + n) return 1;
	}
	// A reference read stays good after its element is gone.
	final kept = all[7].owner;
	all.truncate(0);
	collect();
	for (i in 0...20000) garbage += new Owner(i).name.byteLength();
	return kept.id == 7 && kept.name == "owner7" && garbage > 0 ? 0 : 2;
}

function collect():Void {
	#if !wasm
	std.memory.Collector.collectFully();
	#end
}

/** An array that entered typed code as an `Array<Dynamic>` is reached through a header that leads to its lanes. */
function forwarded():Int {
	var loose:Array<Dynamic> = [new Point(1.0, 2.0), new Point(3.0, 4.0)], hidden:Dynamic = loose;
	var typed:Array<Point> = cast hidden;
	typed[1].x += 10.0;
	for (n in 0...20) typed.push(new Point(n, n));
	if (readX(typed, 1) != 13.0 || typed[1].y != 4.0 || typed[21].x != 19.0) return 1;
	final seen:Point = loose[1];
	return seen.x == 13.0 && loose.length == 22 && throws(() -> readX(typed, 22)) ? 0 : 2;
}

function main():Int {
	var groups = [
		readsFields,
		() -> copies([new Point(0.0, 0.0), new Point(1.0, 2.0)],
			[for (_ in 0...2) new Box(new Point(1.0, 1.0), new Point(3.0, 3.0))], 1),
		stale,
		outOfRange,
		grows,
		references,
		forwarded
	];
	for (index in 0...groups.length) {
		var failed = groups[index]();
		if (failed != 0) return 100 + index * 10 + failed;
	}
	return 42;
}

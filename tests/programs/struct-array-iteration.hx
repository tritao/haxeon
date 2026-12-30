// Loops over struct arrays, their reference fields written in place, elements that were never written, and the elements as bytes
// (docs/design/UNBOXED_STRUCT_ARRAYS.md, phase 2). A loop reads the array's length and element at each step, so what its body does
// to the array is seen; an element that was never written is an error to read wherever it is; and a reference stored into an
// element is one the collector follows.

import std.Exception;
import std.bytes.Bytes;

struct Point {
	public var x:Float;
	public var y:Float;
}

class Owner {
	public var id:Int;
	public var name:String;

	public function new(id:Int) {
		this.id = id;
		name = "owner" + id;
	}
}

struct Item {
	public var id:Int;
	public var owner:Owner;
	public var label:String;
	public var spare:Null<Owner>;
}

enum Shape {
	Dot;
	Circle(radius:Float);
}

/** Every width, with padding between and after the fields: 40 bytes each. */
struct Vertex {
	public var position:Float32;
	public var flag:Bool;
	public var small:UInt16;
	public var at:Point;
	public var color:Int;
	public var tag:UInt8;
	public var wide:Int64;

	public function new(n:Int) {
		position = cast(n + 0.5);
		flag = n % 2 == 1;
		small = cast(65535 - n);
		at = new Point(n, -n);
		color = n * 0x01020304;
		tag = cast(200 + n);
		wide = Int64.fromHalves(n, -1 - n);
	}
}

function points(count:Int):Array<Point>
	return [for (n in 0...count) new Point(n, n * 10.0)];

function throws(body:() -> Void):Bool {
	try {
		body();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

function collect():Void {
	#if !wasm
	std.memory.Collector.collectFully();
	#end
}

@:noInline function sum(all:Array<Point>):Float {
	var total = 0.0;
	for (p in all) total += p.x + p.y;
	return total;
}

@:noInline function weighted(all:Array<Point>):Float {
	var total = 0.0;
	for (i => p in all) total += i * p.x + p.y;
	return total;
}

@:noInline function guardedSum(all:Array<Point>):Float {
	var total = 0.0;
	try {
		for (p in all) total += p.x + p.y;
	} catch (_:Exception) {
		total = -1.0;
	}
	return total;
}

/** Handlers inside the loop go round it, past the element that threw. */
@:noInline function skipping(all:Array<Point>):Float {
	var total = 0.0;
	for (p in all) {
		if (p.x == 1.0) continue;
		try {
			if (p.x == 2.0) throw new Exception("skipped");
			if (p.x == 5.0) break;
			total += p.x;
		} catch (_:Exception) {
			total += 1000.0;
			continue;
		}
		total += 0.25;
	}
	return total;
}

@:noInline function byHand(all:Array<Point>):Float {
	var total = 0.0, steps = 0;
	final each = all.iterator();
	while (each.hasNext() && steps < 100) {
		steps++;
		try {
			final p = each.next();
			total += p.x;
			if (p.x == 1.0) throw new Exception("one");
		} catch (_:Exception) {
			total += 100.0;
		}
	}
	return total + steps * 10000.0;
}

@:noInline function pairsOf(all:Array<Point>):Float {
	var total = 0.0;
	try {
		for (a in all)
			for (i => b in all) {
				if (i > 2) break;
				total += a.x * b.y;
			}
	} catch (_:Exception) {
		return -1.0;
	}
	return total;
}

/** The body appends while the array is short, then shortens it: the loop sees both. */
@:noInline function changing(all:Array<Point>, guarded:Bool):Float {
	var total = 0.0;
	if (guarded)
		try {
			for (p in all) {
				if (all.length < 6) all.push(new Point(p.x + 100.0, 0.0));
				else all.pop();
				total += p.x;
			}
		} catch (_:Exception) {
			return -1.0;
		}
		else
			for (p in all) {
				if (all.length < 6) all.push(new Point(p.x + 100.0, 0.0));
				else all.pop();
				total += p.x;
			}
	return total;
}

/** The element of a step is a value: writes to the array after it was read do not show. */
@:noInline function snapshots(all:Array<Point>):Float {
	var total = 0.0;
	for (i => p in all) {
		all[i].x = 1000.0;
		total += p.x;
	}
	return total;
}

@:noInline function shapes(all:Array<Shape>, maybe:Array<Null<Point>>):Float {
	var total = 0.0;
	for (shape in all)
		switch shape {
			case Dot: total += 1.0;
			case Circle(radius): total += radius;
		}
	for (i => p in maybe)
		total += p == null ? i * 100.0 : p.x;
	return total;
}

function iterates():Int {
	final all = points(8), none:Array<Point> = [];
	if (sum(all) != 308.0 || sum(none) != 0.0) return 1;
	if (weighted(all) != 420.0 || weighted(none) != 0.0) return 2;
	if (guardedSum(all) != 308.0 || guardedSum(none) != 0.0) return 3;
	if (skipping(all) != 1007.75) return 4;
	if (byHand(points(3)) != 30103.0) return 5;
	if (pairsOf(points(5)) != 300.0) return 6;
	if (changing(points(3), false) != changing(points(3), true) || changing(points(3), true) != 405.0) return 7;
	if (snapshots(all) != 28.0 || all[7].x != 1000.0) return 8;
	return shapes([Dot, Circle(2.5), Dot], [new Point(1.0, 0.0), null, new Point(3.0, 0.0)]) == 108.5 ? 0 : 9;
}

#if !wasm
/**
 * Elements 1 and 3 of four were never written: what a null in an untyped array is once it is an array of structs. On Wasm such an
 * array does not convert at all.
 */
function holed():Array<Point> {
	final loose:Array<Dynamic> = [new Point(1.0, 10.0), null, new Point(3.0, 30.0), null];
	final hidden:Dynamic = loose;
	return cast hidden;
}

@:noInline function readX(all:Array<Point>, i:Int):Float
	return all[i].x;

@:noInline function writeX(all:Array<Point>, i:Int):Void
	all[i].x = 7.0;

@:noInline function put(all:Array<Point>, i:Int):Void
	all[i] = new Point(i, i);

function sparse():Int {
	final all = holed();
	if (all.length != 4 || readX(all, 0) != 1.0 || readX(all, 2) != 3.0) return 1;
	for (i in [-1, 1, 3, 4])
		if (!throws(() -> readX(all, i)) || !throws(() -> writeX(all, i))) return 2;
	if (!throws(() -> sum(all)) || guardedSum(all) != -1.0) return 3;
	if (!throws(() -> Bytes.viewStructs(all))) return 4;
	// Filled out of order: each hole ends when it is written, and the last makes the array dense.
	put(all, 3);
	if (readX(all, 3) != 3.0 || !throws(() -> readX(all, 1))) return 5;
	all.push(new Point(9.0, 9.0));
	if (readX(all, 4) != 9.0 || !throws(() -> readX(all, 1))) return 6;
	put(all, 1);
	if (sum(all) != 11.0 + 2.0 + 33.0 + 6.0 + 18.0) return 7;
	// Shortened past its holes, an array is dense again; one shortened to a hole is not.
	final short = holed();
	short.truncate(3);
	short.push(new Point(4.0, 4.0));
	if (readX(short, 3) != 4.0 || !throws(() -> readX(short, 1))) return 8;
	short.truncate(1);
	short.push(new Point(2.0, 2.0));
	return sum(short) == 15.0 ? 0 : 9;
}
#end

/** A map keeps its values in an array whose slots are cleared and written again. */
function mapped():Int {
	final map:Map<Int, Point> = [];
	for (n in 0...100) map.set(n, new Point(n, 0.0));
	for (n in 0...100)
		if (n % 3 != 0) map.remove(n);
	var total = 0.0;
	for (p in map) total += p.x;
	if (total != 1683.0 || map.exists(1)) return 1;
	for (n in 0...100) map.set(n, new Point(n, 1.0));
	total = 0.0;
	for (n => p in map) total += p.x + p.y - n;
	return total == 100.0 ? 0 : 2;
}

@:noInline function setOwner(items:Array<Item>, i:Int, owner:Owner):Void
	items[i].owner = owner;

@:noInline function setLabel(items:Array<Item>, i:Int, label:String):Void
	items[i].label = label;

@:noInline function setSpare(items:Array<Item>, i:Int, owner:Null<Owner>):Void
	items[i].spare = owner;

/** New objects stored into an array that has survived collections, with nothing else naming them. */
function references():Int {
	final items = [for (n in 0...300) new Item(n, new Owner(n), "", null)];
	collect();
	var garbage = 0;
	for (round in 1...6) {
		for (i in 0...items.length) {
			setOwner(items, i, new Owner(round * 1000 + i));
			setLabel(items, i, "label" + (round + i));
			setSpare(items, i, i % 2 == round % 2 ? new Owner(-i) : null);
			for (n in 0...10) garbage += new Owner(n).name.byteLength();
		}
		collect();
		for (i => item in items) {
			final spare = item.spare;
			if (item.owner.id != round * 1000 + i || item.owner.name != "owner" + (round * 1000 + i)) return 1;
			if (item.label != "label" + (round + i) || item.id != i) return 2;
			if (i % 2 == round % 2 ? spare == null || spare.name != "owner" + -i : spare != null) return 3;
		}
	}
	final kept = items[3].owner;
	if (!throws(() -> setOwner(items, 300, kept)) || !throws(() -> setLabel(items, -1, ""))) return 4;
	return garbage > 0 && items.length == 300 ? 0 : 5;
}

/** What each byte of an element is. */
function laidOut(bytes:Bytes, count:Int):Int {
	final size = Bytes.sizeOf<Vertex>();
	if (size != 40 || bytes.length != count * size) return 1;
	for (n in 0...count) {
		final at = n * size;
		if (bytes.getFloat(at) != n + 0.5 || bytes.get(at + 4) != n % 2 || bytes.getUInt16(at + 6) != 65535 - n)
			return 2;
		if (bytes.getDouble(at + 8) != n || bytes.getDouble(at + 16) != -n) return 3;
		if (bytes.getInt32(at + 24) != n * 0x01020304 || bytes.get(at + 28) != 200 + n) return 4;
		if (bytes.getInt32(at + 32) != -1 - n || bytes.getInt32(at + 36) != n) return 5;
	}
	return 0;
}

function copied():Int {
	final all = [for (n in 0...5) new Vertex(n)], bytes = Bytes.ofStructs(all);
	final failed = laidOut(bytes, 5);
	if (failed != 0) return failed;
	all[0].color = 5;
	return bytes.getInt32(24) == 0 && Bytes.ofStructs(new Array<Vertex>()).length == 0 ? 0 : 6;
}

#if !wasm
@:noInline function viewOfDropped():Bytes
	return Bytes.viewStructs([for (n in 0...5) new Vertex(n)]);

function viewed():Int {
	final all = [for (n in 0...5) new Vertex(n)], view = Bytes.viewStructs(all);
	final failed = laidOut(view, 5);
	if (failed != 0) return failed;
	if (view.compare(Bytes.ofStructs(all)) != 0) return 6;
	// One memory: a write to either is seen through both.
	all[2].color = 77;
	view.setDouble(40 + 8, 12.5);
	if (view.getInt32(2 * 40 + 24) != 77 || all[1].at.x != 12.5) return 7;
	if (!throws(() -> view.get(5 * 40)) || !throws(() -> view.getInt32(-1))) return 8;
	collect();
	all[3].tag = cast 9;
	if (view.get(3 * 40 + 28) != 9) return 9;
	// Grown, the array's elements are elsewhere: the view has what they were, and keeps that memory from being used again.
	for (n in 5...400) all.push(new Vertex(n));
	all[0].color = 1;
	var garbage = 0;
	for (_ in 0...2000) garbage += Bytes.alloc(200).length;
	collect();
	if (view.length != 200 || view.getInt32(24) != 0 || view.getInt32(2 * 40 + 24) != 77) return 10;
	view.setInt32(24, 3);
	if (all[0].color != 1 || Bytes.viewStructs(all).length != 400 * 40 || garbage == 0) return 11;
	// The view alone keeps its memory.
	final dropped = viewOfDropped();
	for (_ in 0...2000) garbage += Bytes.alloc(200).length;
	collect();
	if (laidOut(dropped, 5) != 0) return 12;
	// Shortened, the memory stays the array's and the view's.
	final few = points(4), four = Bytes.viewStructs(few);
	few.truncate(2);
	few.push(new Point(5.0, 6.0));
	if (four.length != 64 || four.getDouble(32) != 5.0 || four.getDouble(0) != 0.0) return 13;
	return Bytes.viewStructs(new Array<Point>()).length == 0 ? 0 : 14;
}
#end

function main():Int {
	final groups = [iterates, mapped, references, copied #if !wasm, sparse, viewed #end];
	for (index in 0...groups.length) {
		final failed = groups[index]();
		if (failed != 0) return 100 + index * 20 + failed;
	}
	return 42;
}

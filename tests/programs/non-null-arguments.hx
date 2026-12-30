// Arguments and fields the whole program proves never null need no check (IrNonNullFields), but a declared non-null type,
// null-safe code included, is never trusted: null still reaches one through Dynamic, an array read, a closure or a field no
// constructor sets, and dereferencing it there throws a catchable null access.
@:nullSafety(Strict)
class Point {
	public final x:Int;
	public final y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

@:nullSafety(Strict)
class Segment {
	public final from:Point;
	public final to:Point;
	public final label:String;

	public function new(from:Point, to:Point, label:String) {
		this.from = from;
		this.to = to;
		this.label = label;
	}
}

@:nullSafety(Off)
class Loose {
	public var point:Point;
	public var other:Point;

	public function new(point:Point) {
		this.point = point;
	}
}

/** Every call passes a fresh segment: its argument, and the final fields it reads, need no check. */
@:nullSafety(Strict)
function length(segment:Segment):Int
	return Math.trunc(Math.abs(segment.to.x - segment.from.x) + Math.abs(segment.to.y - segment.from.y))
		+ segment.label.byteLength();

/** Forwards its own argument, which every caller gives non-null. */
@:nullSafety(Strict)
function measured(segment:Segment):Int
	return length(segment);

/** Typed non-null, but one caller passes null through Dynamic: it keeps its check. */
@:nullSafety(Strict)
function sumThroughDynamic(point:Point):Int
	return point.x + point.y;

/** Typed non-null, but one caller passes an array element past the end. */
@:nullSafety(Strict)
function sumFromArray(point:Point):Int
	return point.x + point.y;

/** Typed non-null, but called through a closure. */
@:nullSafety(Strict)
function sumThroughClosure(point:Point):Int
	return point.x + point.y;

function sumLoose(loose:Loose):Int
	return loose.other.x;

function throws(run:() -> Int):Bool {
	try {
		run();
	} catch (e:Dynamic) {
		return true;
	}
	return false;
}

function main():Int {
	var total = 0;
	for (index in 0...3)
		total += measured(new Segment(new Point(index, 0), new Point(index + 3, 4), "ab"));
	if (total != 27)
		return 1;
	if (sumThroughDynamic(new Point(1, 2)) != 3 || sumFromArray(new Point(3, 4)) != 7)
		return 2;
	var missing:Dynamic = null;
	if (!throws(() -> sumThroughDynamic(missing)))
		return 3;
	var points = [new Point(5, 6)];
	if (!throws(() -> sumFromArray(points[3])))
		return 4;
	var call:Point->Int = sumThroughClosure;
	if (call(new Point(7, 8)) != 15)
		return 5;
	var nothing:Dynamic = null;
	if (!throws(() -> call(nothing)))
		return 6;
	// `other` is never set: reading through it throws.
	if (!throws(() -> sumLoose(new Loose(new Point(1, 1)))))
		return 7;
	return 42;
}

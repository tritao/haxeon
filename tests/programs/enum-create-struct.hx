// `Type.createEnum` and `Type.createEnumIndex` with struct arguments, and on an enum whose every constructor takes arguments:
// called without any, each choice of constructor throws, which once left the call without a type to lower.
struct Point {
	public final x:Int;
	public final y:Int;
}

struct Segment {
	public var from:Point;
	public var weight:Float;
	public var name:String;
}

enum Single {
	Hold(p:Point);
}

enum Shape {
	Dot(p:Point);
	Line(a:Segment, b:Segment, end:Null<Point>);
}

enum Slot<T> {
	Full(value:T);
	Pair(first:T, second:T);
}

function thrown(make:() -> Dynamic):String {
	try {
		make();
	} catch (error:Exception) {
		return error.message;
	}
	return "";
}

function throwsWithoutUse():Bool {
	try {
		runtime.EnumOf.createEnum(Shape, "Dot");
	} catch (error:Exception) {
		return error.message == "Constructor Shape.Dot takes parameters";
	}
	return false;
}

function isPoint(p:Point, x:Int, y:Int):Bool
	return p.x == x && p.y == y;

function main():Int {
	final point = new Point(3, 4);
	switch runtime.EnumOf.createEnum(Single, "Hold", [point]) {
		case Hold(p): if (!isPoint(p, 3, 4)) return 1;
	}
	final dot = runtime.EnumOf.createEnumIndex(Shape, 0, [point]);
	switch dot {
		case Dot(p): if (!isPoint(p, 3, 4)) return 2;
		case Line(_, _, _): return 3;
	}

	// The payload is a copy: a later write to the argument does not reach it.
	var segment = new Segment(point, 1.5, "s");
	final line = runtime.EnumOf.createEnum(Shape, "Line", [segment, segment, null]);
	segment.weight = 9.0;
	switch line {
		case Line(a, b, null):
			if (!isPoint(a.from, 3, 4) || a.weight != 1.5 || b.weight != 1.5 || b.name != "s") return 4;
		default: return 5;
	}
	switch runtime.EnumOf.createEnum(Shape, "Line", [segment, segment, point]) {
		case Line(a, _, end): if (a.weight != 9.0 || end == null || !isPoint(end, 3, 4)) return 6;
		default: return 7;
	}

	// On an enum held as a value, and a generic one.
	final held:Enum<Shape> = Shape;
	switch runtime.EnumOf.createEnum(held, "Dot", [point]) {
		case Dot(p): if (!isPoint(p, 3, 4)) return 8;
		default: return 9;
	}
	final slot:Slot<Point> = runtime.EnumOf.createEnum(Slot, "Pair", [point, new Point(5, 6)]);
	switch slot {
		case Pair(first, second): if (!isPoint(first, 3, 4) || !isPoint(second, 5, 6)) return 10;
		default: return 11;
	}

	// Without the arguments every constructor takes.
	if (!throwsWithoutUse()) return 12;
	if (thrown(() -> runtime.EnumOf.createEnumIndex(Shape, 1)) != "Constructor Shape.Line takes parameters") return 13;
	if (thrown(() -> runtime.EnumOf.createEnum(Shape, "Dot", [])) != "Constructor Shape.Dot takes parameters")
		return 14;
	if (thrown(() -> runtime.EnumOf.createEnum(Slot, "Full")) != "Constructor Slot.Full takes parameters") return 15;
	return 42;
}

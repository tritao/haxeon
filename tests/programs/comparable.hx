import std.Comparison;

// Comparable: the order the compiler writes for structs (fields in declaration order) and enums (cases in declaration
// order, then payloads), a written compare, primitives (NaN last), nullables (null first), and generic code over it.
struct Version implements Comparable {
	public var major:Int;
	public var minor:Int;
	public var label:String;

	public function new(major:Int, minor:Int, label:String) {
		this.major = major;
		this.minor = minor;
		this.label = label;
	}
}

/** Ordered by length first: a written order. */
struct Word implements Comparable {
	public var text:String;

	public function new(text:String)
		this.text = text;

	public function compare(other:Word):Int
		return text.byteLength() - other.text.byteLength();
}

enum Priority implements Comparable {
	Low;
	Medium;
	High;
}

enum Shape implements Comparable {
	Dot;
	Circle(radius:Float);
	Box(width:Int, height:Int);
}

abstract Meters(Int) from Int {}

function sign(value:Int):Int
	return value < 0 ? -1 : value > 0 ? 1 : 0;

/** A generic function of its own over Comparable values. */
function largest<T:Comparable>(values:Array<T>):T {
	var best = values[0];
	for (value in values)
		if (Comparison.compare(value, best) > 0)
			best = value;
	return best;
}

function main():Int {
	if (sign(Comparison.compare(1, 2)) != -1 || sign(Comparison.compare(2, 1)) != 1 || Comparison.compare(3, 3) != 0)
		return 1;
	if (sign(Comparison.compare(1.5, Math.NaN)) != -1 || Comparison.compare(Math.NaN, Math.NaN) != 0
		|| Comparison.compare(-0.0, 0.0) != 0 || sign(Comparison.compare(false, true)) != -1)
		return 2;
	if (sign(Comparison.compare("apple", "banana")) != -1 || sign(Comparison.compare("app", "apple")) != -1
		|| Comparison.compare("same", "same") != 0 || sign(Comparison.compare("b", "a")) != 1)
		return 3;
	if (sign(Comparison.compare(new Version(1, 2, "a"), new Version(1, 10, "a"))) != -1
		|| sign(Comparison.compare(new Version(2, 0, "a"), new Version(1, 9, "z"))) != 1
		|| sign(Comparison.compare(new Version(1, 2, "b"), new Version(1, 2, "a"))) != 1
		|| Comparison.compare(new Version(1, 2, "a"), new Version(1, 2, "a")) != 0)
		return 4;
	if (sign(Comparison.compare(new Word("zz"), new Word("aaa"))) != -1)
		return 5;
	if (sign(Comparison.compare(Low, High)) != -1 || Comparison.compare(Medium, Medium) != 0)
		return 6;
	if (sign(Comparison.compare(Dot, Circle(1))) != -1 || sign(Comparison.compare(Circle(2), Circle(1))) != 1
		|| sign(Comparison.compare(Box(1, 5), Box(2, 0))) != -1 || sign(Comparison.compare(Box(1, 5), Box(1, 4))) != 1
		|| Comparison.compare(Box(3, 3), Box(3, 3)) != 0 || sign(Comparison.compare(Circle(9), Box(0, 0))) != -1)
		return 7;
	var none:Null<Int> = null, some:Null<Int> = 4;
	if (sign(Comparison.compare(none, some)) != -1 || sign(Comparison.compare(some, none)) != 1
		|| Comparison.compare(none, none) != 0)
		return 8;
	var near:Meters = 3, far:Meters = 9;
	if (sign(Comparison.compare(near, far)) != -1)
		return 9;

	var versions = [new Version(1, 10, "a"), new Version(0, 9, "z"), new Version(1, 2, "a")];
	Comparison.sort(versions);
	if (versions[0].major != 0 || versions[1].minor != 2 || versions[2].minor != 10)
		return 10;
	var shapes = [Box(1, 1), Dot, Circle(3), Circle(1)];
	Comparison.sort(shapes);
	if (!shapes[0].match(Dot) || !shapes[1].match(Circle(1)) || !shapes[3].match(Box(1, 1)))
		return 11;
	var names = ["pear", "fig", "apple"];
	Comparison.sort(names);
	if (names.join(",") != "apple,fig,pear")
		return 12;
	if (Comparison.min(3, 1) != 1 || Comparison.max("a", "b") != "b" || largest([4, 9, 2]) != 9
		|| largest([Low, High, Medium]) != High || largest([new Word("a"), new Word("abc")]).text != "abc")
		return 13;
	return 42;
}

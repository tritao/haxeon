// ADR 0030: resize(length, fill) and truncate(length) on any element type; array-resize covers the natural defaults.
struct Point {
	public var x:Int;

	public function new(x:Int)
		this.x = x;
}

class Box {
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

enum Shade {
	Light;
	Dark(level:Int);
}

function grown<T>(values:Array<T>, length:Int, fill:T):Array<T> {
	values.resize(length, fill);
	return values;
}

function shortened<T>(values:Array<T>, length:Int):Int {
	values.truncate(length);
	return values.length;
}

function reserved<T>(values:Array<T>, capacity:Int):Array<T> {
	values.reserve(capacity);
	return values;
}

struct Label {
	public final name:String;
	public final index:Int;

	public function new(name:String, index:Int) {
		this.name = name;
		this.index = index;
	}
}

function main():Int {
	var names = ["a"];
	var alias = names;
	names.resize(3, "-");
	if (alias.join("") != "a--")
		return 1;
	names.resize(2, "unused");
	if (names.join("") != "a-")
		return 2;
	var floats = [1.5];
	floats.resize(3, 2.5);
	if (floats.length != 3 || floats[1] != 2.5 || floats[2] != 2.5)
		return 3;
	var shared = new Box(7);
	var boxes:Array<Box> = [];
	boxes.resize(2, shared);
	if (boxes.length != 2 || boxes[0] != shared || boxes[1] != shared)
		return 4;
	// A struct fill is copied: changing the original later leaves the elements as they were.
	var origin = new Point(3);
	var points:Array<Point> = [];
	points.resize(2, origin);
	origin.x = 9;
	if (points.length != 2 || points[0].x != 3 || points[1].x != 3)
		return 5;
	var shades = [Light];
	shades.resize(3, Dark(2));
	var last = switch shades[2] {
		case Dark(level): level;
		case Light: 0;
	};
	if (shades.length != 3 || last != 2)
		return 6;
	if (grown(["x"], 3, "y").join("") != "xyy" || grown([1], 2, 5)[1] != 5)
		return 7;
	var letters = ["a", "b", "c"];
	letters.truncate(1);
	if (letters.length != 1 || letters[0] != "a")
		return 8;
	letters.truncate(5);
	if (letters.length != 1)
		return 9;
	if (shortened([new Point(1), new Point(2)], 1) != 1 || shortened([Light], 4) != 1)
		return 10;
	var labels = [new Label("one", 1)];
	var view = reserved(labels, 100);
	view.reserve(0);
	view.reserve(-1);
	if (view.length != 1 || labels[0].name != "one" || view[0].index != 1) return 11;
	labels.push(new Label("two", 2));
	if (view.length != 2 || view[1].name != "two") return 12;
	var empty:Array<Box> = [];
	empty.reserve(50);
	if (empty.length != 0) return 13;
	empty.push(new Box(9));
	var more = empty.reserve;
	more(90);
	if (empty.length != 1 || empty[0].value != 9) return 14;
	var ints = reserved([1, 2], 100);
	ints.resize(3);
	if (ints[0] != 1 || ints[1] != 2 || ints[2] != 0) return 15;
	return 42;
}

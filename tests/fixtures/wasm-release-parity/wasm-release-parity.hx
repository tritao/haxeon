// What release builds rewrite, printed, so a wrong value shows as a differing line (tests/wasm/test-wasm-release-parity.sh):
// checks a loop proves, functions and types nothing reaches and the indexes left over, closures, generics, enums, exceptions,
// dispatch and collections.
import std.Exception;
import std.memory.Arena;

interface Shape {
	function area():Int;
	function name():String;
}

class Square implements Shape {
	final side:Int;

	public function new(side:Int)
		this.side = side;

	public function area():Int
		return side * side;

	public function name():String
		return "square";
}

class Rect implements Shape {
	final width:Int;
	final height:Int;

	public function new(width:Int, height:Int) {
		this.width = width;
		this.height = height;
	}

	public function area():Int
		return width * height;

	public function name():String
		return "rect";
}

/** Nothing reaches it: a release build drops it and renumbers what follows. */
class Unused {
	public static function value():Int
		return 1;
}

class Box<T> {
	public final value:T;

	public function new(value:T)
		this.value = value;

	public function map<R>(f:T->R):Box<R>
		return new Box<R>(f(value));
}

enum Node {
	Leaf(value:Int);
	Pair(left:Node, right:Node);
}

function total(node:Node):Int
	return switch node {
		case Leaf(value): value;
		case Pair(left, right): total(left) + total(right);
	}

function loops():String {
	var values = [for (i in 0...200) i * 3];
	var forward = 0, backward = 0;
	for (i in 0...values.length)
		forward += values[i];
	var i = values.length - 1;
	while (i >= 0) {
		backward += values[i];
		i -= 2;
	}
	return '$forward $backward';
}

function views():String {
	var arena = new Arena();
	var slice = arena.alloc<Int>(64);
	for (i in 0...slice.length)
		slice.set(i, i * i);
	var sum = 0;
	for (i in 0...slice.length)
		sum += slice.get(i);
	var raw = arena.allocBytes(32);
	// Wraps past 255.
	var byte:UInt8 = 0;
	for (i in 0...raw.length) {
		raw.set(i, byte);
		byte += 100;
	}
	var view = raw.asView();
	var bytes = 0;
	for (i in 0...view.length)
		bytes += view.get(i);
	arena.dispose();
	return '$sum $bytes';
}

function closures():String {
	var count = 0;
	var add = (by:Int) -> count += by;
	for (i in 1...11)
		add(i);
	var box = new Box<Int>(count).map(v -> "n" + v).map(s -> s.byteLength());
	return '$count ${box.value}';
}

function thrown(limit:Int):String {
	var caught = 0, cleaned = 0;
	for (i in 0...limit) {
		try {
			defer cleaned++;
			if (i % 3 == 0)
				throw new Exception('at $i');
		} catch (error:Exception) {
			caught += error.message.byteLength();
		}
	}
	return '$caught $cleaned';
}

function dispatch():String {
	var shapes:Array<Shape> = [new Square(3), new Rect(2, 5), new Square(4)];
	var sum = 0, names = "";
	for (shape in shapes) {
		sum += shape.area();
		names += shape.name() + ";";
	}
	return '$sum $names';
}

function collections():String {
	var counts = new Map<String, Int>();
	for (word in "b a c a b a".split(" "))
		counts.set(word, (counts.get(word) ?? 0) + 1);
	var parts = [for (key => value in counts) '$key=$value'];
	var sorted = [5, 1, 4, 2, 3];
	sorted.sort((a, b) -> a - b);
	return parts.join(",") + " " + sorted.join("");
}

function main():Int {
	println(loops());
	println(views());
	println(closures());
	println("" + total(Pair(Leaf(1), Pair(Leaf(2), Leaf(39)))));
	println(thrown(10));
	println(dispatch());
	println(collections());
	try {
		[1, 2, 3][3] = 0;
		var values = [1];
		println("" + values[5]);
	} catch (error:Exception) {
		println("out of range");
	}
	return 42;
}

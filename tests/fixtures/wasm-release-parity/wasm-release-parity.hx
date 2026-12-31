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

/** Remainders by powers of two, which release Wasm computes without dividing, of values no constant folds. */
function remainders():String {
	var out = "";
	for (x in [0, 1, -1, 5, -5, 8, -8, 2147483647, -2147483647, -2147483647 - 1])
		out += '${x % 2} ${x % -4} ${x % 1024} ${x % 1073741824} ${x % 2147483648};';
	return out;
}

/** Reads a loop proves, and one past the length of an array whose storage still has room, which must throw. */
function scans():String {
	var cumulative = [0.25, 0.5, 0.75, 1.0], picks = "";
	for (i in 0...9) {
		var item = i / 8, pick = 0;
		while (pick < cumulative.length - 1 && item >= cumulative[pick])
			pick++;
		picks += pick;
	}
	var values = [1, 2, 3, 4], index = 0;
	try {
		while (index < 4) {
			picks += ' ${values[index]}';
			values.pop();
			index++;
		}
	} catch (error:Exception) {
		picks += " past";
	}
	return picks;
}

/** Keys removed from and added to a map past its small form, over tombstones and compactions. */
function churn():String {
	var map = new Map<Int, Int>(), sum = 0, removed = 0;
	for (i in 0...4000) {
		map.set((i * 37) % 257, i);
		if (map.remove((i * 91) % 257))
			removed++;
		sum += map.get((i * 13) % 257) ?? -1;
	}
	return '$sum $removed ${map.size()}';
}

/** Writes that split characters, which a Wasm host takes as text and so must be given whole. */
function splitWrites():Void {
	var bytes = std.bytes.Bytes.ofString("h\u00e9llo \u2713 \ud83d\ude00\n"), output = std.io.Stdio.stdout();
	var offset = 0;
	while (offset < bytes.length) {
		var count = bytes.length - offset < 3 ? bytes.length - offset : 3;
		output.write(bytes, offset, count).unwrap();
		offset += count;
	}
	output.flush().unwrap();
}

function main():Int {
	println(remainders());
	println(scans());
	println(churn());
	splitWrites();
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

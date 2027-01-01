/**
 * One value of each kind the debugger scripts print (tools/debug), for tests/integration/test-aot-debug-printers.sh: it stops
 * in `stop`, whose parameters hold them, and in the runtime's native that `stop` calls.
 */
import std.bytes.Bytes;

class Item {
	public var id:Int;
	public var label:String;
	public var count:Null<Int>;
	public var missing:Null<Int>;

	public function new(id:Int, label:String) {
		this.id = id;
		this.label = label;
		count = 42;
		missing = null;
	}
}

enum Shape {
	Empty;
	Circle(radius:Float, name:String);
	Pair(count:Int, inner:Shape);
}

class AotDebugPrinters {
	static function stop(ascii:String, unicode:String, bytes:Bytes, ints:Array<Int>, names:Array<String>, empty:Shape,
			pair:Shape,
			dynInt:Dynamic, dynText:Dynamic, dynShape:Dynamic, nulls:Array<Null<Int>>, item:Item, map:Map<String, Int>,
			add:Int->Int):Int {
		// A call into the runtime, for a backtrace through C.
		var copy = Bytes.ofString(unicode);
		return copy.length + bytes.length + ints.length + names.length + ascii.byteLength() + add(1);
	}

	static function main() {
		var bytes = Bytes.alloc(4);
		bytes.set(0, 65);
		bytes.set(1, 66);
		bytes.set(2, 0);
		bytes.set(3, 255);
		var map = new Map<String, Int>();
		for (index in 0...6)
			map.set("k" + index, index);
		map.remove("k2");
		var offset = 10;
		var result = stop("hello", "héllo ✓ 😀", bytes, [1, 2, 3], ["alpha", "beta"], Empty, Pair(7, Circle(2.5, "c")),
			99,
			"dyn text", Circle(4.0, "d"), [1, null, 3], new Item(5, "five"), map, value -> value + offset);
		trace(result);
	}
}

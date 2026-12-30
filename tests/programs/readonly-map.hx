// std.collections.ReadonlyMap: a map seen only to read, without a copy.
import runtime.ValueText;
import std.Exception;
import std.collections.ReadonlyMap;

struct Point implements Hashable {
	public var x:Int;
	public var y:Int;
}

enum Side {
	Left;
	Right;
}

class Item {
	public final name:String;

	public function new(name:String)
		this.name = name;
}

class Registry {
	final items:Map<String, Item> = [];

	public function new() {}

	public function add(item:Item):Void
		items.set(item.name, item);

	public function view():ReadonlyMap<String, Item>
		return items;
}

function total(values:ReadonlyMap<String, Int>):Int {
	var result = 0;
	for (value in values)
		result += value;
	return result;
}

function sizeOf<K, V>(values:ReadonlyMap<K, V>):Int
	return values.size();

function found(values:ReadonlyMap<String, Item>, key:String):String {
	if (values.exists(key))
		return values.get(key).name + values[key].name;
	final item = values[key];
	return item == null ? "none" : item.name;
}

// Making a view, and every lookup and loop through one, allocates nothing on any target. A map itself allocates its walk record
// at the first loop over it (ADR 0029), so `prepare` loops over the maps, and what is counted is the views' alone.
class ReadonlyMapCensus {
	static var texts:Map<String, Item> = [];
	static var numbers:Map<Int, Int> = [];

	public static function prepare():Void {
		texts = ["one" => new Item("one"), "two" => new Item("two")];
		numbers = [1 => 10, 2 => 20];
		for (item in texts)
			for (number in numbers)
				if (item.name.byteLength() > number)
					throw new Exception("no such entry");
	}

	static function read(items:ReadonlyMap<String, Item>, counts:ReadonlyMap<Int, Int>):Int {
		var sum = items.size() + (items.isEmpty() ? 1 : 0) + (items.exists("two") ? 1 : 0) + (counts[1] ?? 0)
			+ (counts.get(3) ?? 0);
		if (items.exists("one"))
			sum += items["one"].name.byteLength();
		for (value in counts)
			sum += value;
		for (key in counts.keys())
			sum += key;
		for (key => value in counts)
			sum += key * value;
		for (item in items)
			sum += item.name.byteLength();
		return sum;
	}

	public static function perform(n:Int):Int {
		for (_ in 0...n)
			if (read(texts, ReadonlyMap.fromMap(numbers)) != 2 + 1 + 10 + 3 + 30 + 3 + 50 + 6)
				return -1;
		return n;
	}
}

function main():Int {
	final values = ["a" => 3, "b" => 1, "c" => 4];
	final view:ReadonlyMap<String, Int> = values;
	if (view.size() != 3 || view.isEmpty() || view.get("a") != 3 || view["b"] != 1 || view["z"] != null
		|| view.get("z") != null || !view.exists("c") || view.exists("z") || total(values) != 8
		|| total(["q" => 5]) != 5)
		return 1;
	// It is the map, not a copy.
	values.set("d", 9);
	values["a"] = 2;
	values.remove("b");
	if (view.size() != 3 || view["a"] != 2 || view["d"] != 9 || view.exists("b")
		|| ReadonlyMap.fromMap(values)["d"] != 9 || sizeOf(view) != 3 || sizeOf(values) != 3
		|| sizeOf([1 => 0.5]) != 1)
		return 2;
	// What makes a map makes one of its own.
	final copied = view.copy();
	copied["a"] = 100;
	copied.clear();
	if (values["a"] != 2 || view.size() != 3 || copied.size() != 0)
		return 3;
	final keys = view.keyArray(), numbers = view.valueArray();
	keys.push("e");
	numbers.push(0);
	if (keys.join(",") != "a,c,d,e" || numbers.join(",") != "2,4,9,0" || view.size() != 3)
		return 4;
	// In the order the keys were added, as the map is.
	if ([for (key in view.keys()) key].join("") != "acd" || [for (value in view.values()) value].join("") != "249"
		|| [for (key => value in view) key + value].join("") != "a2c4d9"
		|| [for (key => value in view) if (value > 3) value => key].size() != 2)
		return 5;
	var walked = "";
	for (value in view)
		walked += value;
	for (key in view.keys())
		walked += key;
	for (key => value in view)
		walked += key + value;
	if (walked != "249acda2c4d9")
		return 6;
	final iterator = view.iterator(), entries = view.keyValueIterator(), held = view.keys();
	iterator.next();
	entries.next();
	held.next();
	final entry = entries.next();
	if (iterator.next() != 4 || entry.key != "c" || entry.value != 4 || held.next() != "c" || !held.hasNext())
		return 7;
	if (view.toString() != "[a => 2, c => 4, d => 9]" || view.toString() != values.toString()
		|| '$view' != '$values' || ValueText.of(view) != ValueText.of(values))
		return 8;
	final registry = new Registry(), items = registry.view();
	registry.add(new Item("one"));
	if (found(items, "one") != "oneone" || found(items, "two") != "none" || (items["two"]?.name ?? "-") != "-")
		return 9;
	// Every storage a map chooses by its keys and values.
	final ints:ReadonlyMap<Int, Float> = [1 => 0.5, 2 => 1],
		floats:ReadonlyMap<Float, Bool> = [0.5 => true],
		longs:ReadonlyMap<Int64, Int> = [5000000000 => 1],
		sides:ReadonlyMap<Side, Point> = [Left => Point(1, 2)],
		points:ReadonlyMap<Point, String> = [Point(3, 4) => "p"],
		nested:ReadonlyMap<String, ReadonlyMap<Int, Float>> = ["n" => ints];
	if ((ints[1] ?? 0.0) + (ints[2] ?? 0.0) != 1.5 || floats[0.5] != true || longs[5000000000] != 1
		|| sides[Left]?.y != 2 || sides.exists(Right) || points[Point(3, 4)] != "p" || points.exists(Point(4, 3))
		|| nested["n"]?.size() != 2 || nested["n"]?.get(1) != 0.5)
		return 10;
	final none:ReadonlyMap<String, Int> = [],
		maybe:Null<ReadonlyMap<String, Int>> = values,
		absent:Null<ReadonlyMap<String, Int>> = null;
	if (!none.isEmpty() || none.toString() != "[]" || maybe == null || maybe.size() != 3 || absent != null)
		return 11;
	// A map entry known to be null can be read again.
	if (values.get("z") != null || values["z"] != null || view["z"] != null)
		return 12;
	ReadonlyMapCensus.prepare();
	#if !wasm
	final before = std.memory.Collector.allocatedBytes();
	#end
	if (ReadonlyMapCensus.perform(1024) != 1024)
		return 13;
	#if !wasm
	if (std.memory.Collector.allocatedBytes() != before)
		return 14;
	#end
	return 42;
}

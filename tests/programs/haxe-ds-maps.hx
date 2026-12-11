import haxe.Constraints.IMap;
import haxe.ds.IntMap;
import haxe.ds.StringMap;

/** A value stored by value in a map's value array. */
struct Point {
	public final x:Int;
	public final y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

/** Reads through Haxe's interface, as code written against `IMap` does. */
function total(map:IMap<String, Int>):Int {
	var sum = 0;
	for (key in map.keys())
		sum += map.get(key) ?? 0;
	return sum;
}

function stringMaps():Bool {
	var scores = new StringMap<Int>();
	scores.set("a", 1);
	scores.set("b", 2);
	scores.set("c", 3);
	scores.set("b", 20);
	if (scores.get("b") != 20 || scores.get("missing") != null || !scores.exists("a") || scores.exists("d"))
		return false;
	if (scores.size() != 3 || total(scores) != 24)
		return false;
	// Keys keep insertion order; removing during a loop over keys() is safe, it walks the keys taken when called.
	var order = "";
	for (key in scores.keys()) {
		order += key;
		scores.remove(key);
	}
	if (order != "abc" || scores.size() != 0 || scores.remove("a"))
		return false;
	for (index in 0...100)
		scores.set('k$index', index);
	for (index in 0...100)
		if (index % 3 != 0)
			scores.remove('k$index');
	var kept = 0, sum = 0;
	for (key => value in scores) {
		if (key != 'k$value')
			return false;
		kept++;
		sum += value;
	}
	if (kept != 34 || sum != 1683)
		return false;
	var values = 0;
	for (value in scores)
		values += value;
	if (values != 1683)
		return false;
	var copy = scores.copy();
	copy.set("k0", 1000);
	if (scores.get("k0") != 0 || copy.get("k0") != 1000 || copy.size() != 34)
		return false;
	scores.clear();
	if (scores.size() != 0 || scores.exists("k3") || scores.toString() != "[]")
		return false;
	var labels = new StringMap<String>();
	labels.set("one", "1");
	labels.set("two", "2");
	return labels.toString() == "[one => 1, two => 2]" && copy.exists("k99");
}

function intMaps():Bool {
	// Keys that differ only in their high bits must still spread over the buckets.
	var flags = new IntMap<Bool>();
	for (index in 0...2000)
		flags.set(index << 12, index % 2 == 0);
	for (index in 0...2000)
		if (flags.get(index << 12) != (index % 2 == 0))
			return false;
	if (flags.exists(1) || flags.get(-5) != null || flags.size() != 2000)
		return false;
	var points = new IntMap<Point>();
	points.set(-1, new Point(1, 2));
	points.set(7, new Point(3, 4));
	var point = points.get(7);
	if (point == null || point.x != 3 || point.y != 4)
		return false;
	var ratios = new IntMap<Float>();
	ratios.set(0, 0.5);
	ratios.set(1, 1.5);
	var keyed = 0.0;
	for (key => value in ratios)
		keyed += key + value;
	if (keyed != 3.0 || ratios.toString() != "[0 => 0.5, 1 => 1.5]")
		return false;
	// Removing every other key, then adding past them, compacts the entries and keeps the rest.
	var counts = new IntMap<Int>();
	for (round in 0...5) {
		for (index in 0...64)
			counts.set(round * 64 + index, index);
		for (index in 0...64)
			if (index % 2 == 1)
				counts.remove(round * 64 + index);
	}
	var listed = [for (key in counts.keys()) key];
	return listed.length == 160 && listed[0] == 0 && listed[1] == 2 && listed[159] == 318
		&& counts.get(318) == 62 && !counts.exists(319);
}

function main():Int
	return stringMaps() && intMaps() ? 42 : 1;

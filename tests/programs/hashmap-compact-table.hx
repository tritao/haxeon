import haxe.ds.IntMap;
import haxe.ds.StringMap;
import std.collections.HashMap;

/** A value class, so a `Map` of it is a `HashMap` that loops walk where the entries are. */
@:value
class Score {
	public final points:Int;

	public function new(points:Int)
		this.points = points;
}

/** A map kept as two arrays in insertion order, searched linearly: what a `HashMap` must agree with. */
class Model {
	public final keys:Array<Int> = [];
	public final values:Array<Int> = [];

	public function new() {}

	public function set(key:Int, value:Int):Void {
		var at = keys.indexOf(key);
		if (at >= 0) {
			values[at] = value;
			return;
		}
		keys.push(key);
		values.push(value);
	}

	public function remove(key:Int):Bool {
		var at = keys.indexOf(key);
		if (at < 0)
			return false;
		keys.splice(at, 1);
		values.splice(at, 1);
		return true;
	}

	public function clear():Void {
		keys.truncate(0);
		values.truncate(0);
	}
}

function sameEntries(map:HashMap<Int, Int>, model:Model):Bool {
	var keys = map.keys(), values = map.values();
	if (map.size() != model.keys.length || keys.length != model.keys.length || values.length != keys.length)
		return false;
	for (index in 0...keys.length)
		if (keys[index] != model.keys[index] || values[index] != model.values[index]
			|| map.get(keys[index]) != values[index])
			return false;
	return true;
}

/** Random operations over a small key range, so keys come back after removal and tombstones pile up and compact. */
function randomOperations():Bool {
	var map = new HashMap<Int, Int>(), model = new Model(), seed = 7;
	for (step in 0...20000) {
		seed = (seed * 1103515245 + 12345) & 0x7fffffff;
		var key = (seed >> 4) % 97 - 20, operation = seed % 10;
		if (operation < 5) {
			map.set(key, step);
			model.set(key, step);
		} else if (operation < 9) {
			if (map.remove(key) != model.remove(key))
				return false;
		} else if (step % 1000 == 999) {
			map.clear();
			model.clear();
		}
		if (map.exists(key) != (model.keys.indexOf(key) >= 0))
			return false;
		if (step % 97 == 0 && !sameEntries(map, model))
			return false;
	}
	return sameEntries(map, model);
}

/** One key stays while others come and go: the removed entries outnumber the buckets in use. */
function churnBesideOneKey():Bool {
	var map = new HashMap<String, Int>();
	map.set("kept", -1);
	for (index in 0...5000) {
		map.set('k$index', index);
		if (!map.remove('k$index'))
			return false;
	}
	map.set("last", 1);
	return map.size() == 2 && map.get("kept") == -1 && map.get("last") == 1 && map.keys().join(",") == "kept,last"
		&& !map.exists("k4999");
}

function edgeKeysAndOrder():Bool {
	var map = new HashMap<Int, Int>();
	// 0 hashes to 0; keys differing only in their high bits share their low bits.
	for (key in [0, -1, 1 << 31, 1 << 30, 1 << 20, 7])
		map.set(key, key + 1);
	if (map.get(0) != 1 || map.get(1 << 31) != (1 << 31) + 1 || map.size() != 6)
		return false;
	// A key removed and added again goes to the end.
	map.remove(0);
	map.set(0, 100);
	if (map.keys().join(",") != [-1, 1 << 31, 1 << 30, 1 << 20, 7, 0].join(","))
		return false;
	// A copy keeps the tombstones' order and is independent of the original.
	map.remove(1 << 30);
	var copy = map.copy();
	copy.set(5, 5);
	map.remove(7);
	if (copy.size() != 6 || copy.get(7) != 8 || map.exists(5) || copy.keys().join(",") != [
		-1,
		1 << 31,
		1 << 20,
		7,
		0,
		5
	].join(","))
		return false;
	if (copy.toString()
		!= '[-1 => 0, ${1 << 31} => ${(1 << 31) + 1}, ${1 << 20} => ${(1 << 20) + 1}, 7 => 8, 0 => 100, 5 => 5]')
		return false;
	// A cleared map is reused from an empty table.
	map.clear();
	if (map.size() != 0 || map.exists(-1) || map.keys().length != 0 || map.toString() != "[]")
		return false;
	for (key in 0...100)
		map.set(key * 3, key);
	for (key in 0...100)
		if (map.get(key * 3) != key)
			return false;
	return map.size() == 100;
}

/** `StringMap`'s loops give the keys of when they started; a key removed by the time it is reached has no value. */
function stringMapLoops():Bool {
	var map = new StringMap<String>();
	for (index in 0...10)
		map.set('k$index', 'v$index');
	map.remove("k1");
	var seen = [];
	for (key => value in map) {
		seen.push('$key=${value ?? "-"}');
		if (key == "k2") {
			map.remove("k5");
			map.set("added", "x");
			map.set("k7", "seven");
		}
	}
	if (seen.join(",") != "k0=v0,k2=v2,k3=v3,k4=v4,k5=-,k6=v6,k7=seven,k8=v8,k9=v9")
		return false;
	// Removing most keys, then adding new ones, compacts the entries during the loop: values are still each key's.
	var labels = new IntMap<String>();
	for (index in 0...64)
		labels.set(index, 'v$index');
	var visited = 0, valued = [];
	for (key => value in labels) {
		visited++;
		if (value != null)
			valued.push('$key=$value');
		if (key == 0) {
			for (index in 1...60)
				labels.remove(index);
			for (index in 100...140)
				labels.set(index, "new");
		}
	}
	if (visited != 64 || valued.join(",") != "0=v0,60=v60,61=v61,62=v62,63=v63")
		return false;
	var keys = 0;
	for (key in labels.keys())
		keys += key;
	var fresh = 0;
	for (value in labels)
		if (value == "new")
			fresh++;
	var added = 0;
	for (index in 100...140)
		added += index;
	return keys == 60 + 61 + 62 + 63 + added && fresh == 40 && labels.size() == 45;
}

/** A `Map` loop walks the entries where they are: a removed entry is skipped, a compaction is followed. */
function mapWalks():Bool {
	var scores = new Map<String, Score>();
	for (index in 0...40)
		scores.set('s$index', new Score(index));
	var sum = 0, visited = 0;
	for (name => score in scores) {
		visited++;
		sum += score.points;
		if (name == "s0") {
			for (index in 1...30)
				scores.remove('s$index');
			for (index in 0...50)
				scores.set('new$index', new Score(1000));
		}
	}
	var kept = 0;
	for (index in 30...40)
		kept += index;
	return visited == 11 && sum == kept && scores.size() == 61;
}

function main():Int
	return randomOperations() && churnBesideOneKey() && edgeKeysAndOrder() && stringMapLoops() && mapWalks() ? 42 : 1;

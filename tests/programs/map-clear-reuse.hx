function fill(map:Map<Int, Int>, start:Int, count:Int):Void {
	for (i in 0...count)
		map.set(start + i, (start + i) * 2);
}

class Key {
	public final id:Int;

	public function new(id:Int)
		this.id = id;
}

/**
 * A map grown large and then cleared after holding only a few entries: the clear empties those entries' buckets alone,
 * and the next fill must find none of the old keys and every new one, including keys that collide in the large table.
 */
function sparseClears():Int {
	var failures = 0;
	var ints:Map<Int, Int> = new Map(), names:Map<String, Int> = new Map(), objects:Map<Key, Int> = new Map();
	var keys = [for (i in 0...2000) new Key(i)];
	for (i in 0...2000) {
		ints.set(i * 1024, i);
		names.set("n" + i, i);
		objects.set(keys[i], i);
	}
	ints.clear();
	names.clear();
	objects.clear();
	for (round in 0...5) {
		var count = 3 + round * 4;
		for (i in 0...count) {
			ints.set((round * 64 + i) * 1024, i);
			names.set("r" + round + "_" + i, i);
			objects.set(keys[round * 64 + i], i);
		}
		for (i in 0...count)
			if (ints.get((round * 64 + i) * 1024) != i || names.get("r" + round + "_" + i) != i
				|| objects.get(keys[round * 64 + i]) != i)
				failures++;
		var seen = 0;
		for (_ in ints.keys())
			seen++;
		for (_ in objects.keys())
			seen++;
		if (seen != count * 2 || ints.exists(1999 * 1024) || names.exists("n5") || objects.exists(keys[1999]))
			failures += 100;
		ints.clear();
		names.clear();
		objects.clear();
		if (ints.exists(round * 64 * 1024) || names.exists("r" + round + "_0") || objects.exists(keys[round * 64]))
			failures += 1000;
	}
	return failures;
}

function main():Int {
	var failures = 0;
	var ints:Map<Int, Int> = new Map();
	// Clear and refill with different keys and sizes so reused storage is exercised across growth.
	for (round in 0...6) {
		var count = round == 3 ? 900 : 40 + round * 7;
		fill(ints, round * 1000, count);
		var total = 0;
		for (key in ints.keys())
			total += ints.get(key) - key;
		var seen = 0;
		for (i in 0...count) {
			if (ints.get(round * 1000 + i) != (round * 1000 + i) * 2)
				failures += 1;
			seen++;
		}
		if (seen != count || total != Math.trunc((count * (count - 1) / 2) + round * 1000 * count))
			failures += 2;
		if (round > 0 && ints.exists((round - 1) * 1000))
			failures += 4;
		ints.remove(round * 1000);
		if (ints.exists(round * 1000))
			failures += 8;
		ints.clear();
		if (ints.exists(round * 1000 + 1))
			failures += 16;
	}
	var names:Map<String, Int> = new Map();
	for (round in 0...4) {
		for (i in 0...30 + round * 20)
			names.set("k" + round + "_" + i, i);
		var count = 0;
		for (key in names.keys())
			count++;
		if (count != 30 + round * 20 || names.get("k" + round + "_5") != 5)
			failures += 32;
		names.clear();
		if (names.exists("k" + round + "_5"))
			failures += 64;
	}
	failures += sparseClears() * 128;
	return failures == 0 ? 42 : failures;
}

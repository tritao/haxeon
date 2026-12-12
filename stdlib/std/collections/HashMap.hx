package std.collections;

import haxeon.Hashing;
import std.text.StringBuilder;

/**
 * The bucket hash of a key's `Hashing.hash`: multiplied by the golden ratio and folded, so keys whose hashes differ only
 * in their high bits (multiples of a power of two, or a hash that does not mix) still spread over the buckets. Both
 * steps are bijective, so two keys have equal bucket hashes exactly when their hashes are equal.
 */
internal inline function bucketHash(hash:Int):Int {
	var mixed = hash * -1640531535;
	return mixed ^ (mixed >>> 16);
}

/**
 * A map whose keys are compared by value, through their `Hashable` conformance: two equal keys are one key. Entries are
 * kept in the order they were added, with open-addressed buckets over them. A removed entry stays in place, cleared, as
 * a tombstone until an insertion compacts the entries, so removal never moves an entry and a loop can walk the entries
 * where they are; a compaction or a clear during a loop is recorded in the loop's `MapWalkRecord`.
 *
 * `HashMap` is made for each layout of its arguments (`@:generic`), so its keys and values are in arrays of their own types:
 * an `Int`, `Float`, `Bool` or struct value is stored unboxed, on every target. Every reference value type (a class, a
 * `String`, an array) shares one class, its values held as `Dynamic`.
 */
@:generic
class HashMap<K:Hashable, V> {
	var keySlots:Null<Array<K>>;
	var valueSlots:Null<Array<V>>;
	var hashes:Null<Array<Int>>;
	var live:Null<Array<Bool>>;

	/**
	 * Two `Int`s per bucket: the entry's position plus one (0 for an empty bucket, -1 for a removed entry's), then its
	 * bucket hash, so a probe rejects a different key without reading the entries.
	 */
	var buckets:Null<Array<Int>>;

	var occupied:Int;
	var count:Int;

	/** The record loops over the map walk with, from the first loop. */
	var walk:Null<MapWalkRecord>;

	/** An empty map. */
	public function new() {
		keySlots = null;
		valueSlots = null;
		hashes = null;
		live = null;
		buckets = null;
		occupied = 0;
		count = 0;
		walk = null;
	}

	/** The bucket of `key`, whose bucket hash is `hash`, or -1. A bucket is the index of its first `Int`. */
	inline function bucketFor(key:K, hash:Int):Int {
		var currentBuckets = buckets, keys = keySlots;
		if (currentBuckets == null || keys == null) return -1;
		var mask = currentBuckets.length - 2, at = (hash << 1) & mask, slot = currentBuckets[at];
		while (slot != 0) {
			if (slot > 0 && currentBuckets[at + 1] == hash && Hashing.keyEquals(keys[slot - 1], key)) return at;
			at = (at + 2) & mask;
			slot = currentBuckets[at];
		}
		return -1;
	}

	/** Puts every live entry in a new table of `capacity` buckets, a power of two. */
	function rebuild(capacity:Int, alive:Array<Bool>, currentHashes:Array<Int>):Array<Int> {
		var next:Array<Int> = [];
		next.resize(capacity * 2);
		var mask = next.length - 2;
		occupied = 0;
		for (entry in 0...alive.length)
			if (alive[entry]) {
				var hash = currentHashes[entry], at = (hash << 1) & mask;
				while (next[at] != 0) at = (at + 2) & mask;
				next[at] = entry + 1;
				next[at + 1] = hash;
				occupied++;
			}
		buckets = next;
		return next;
	}

	/**
	 * Moves the live entries, in order, to the front, and drops the tombstones. A loop may be walking the map: the walk
	 * record keeps the dropped positions.
	 */
	function compact(keys:Array<K>, values:Array<V>, currentHashes:Array<Int>, alive:Array<Bool>):Void {
		var kept = 0, dropped = 0, current = walk;
		if (current != null)
			walk = current.moved(keys.length - count);
		for (entry in 0...keys.length)
			if (alive[entry]) {
				keys[kept] = keys[entry];
				values[kept] = values[entry];
				currentHashes[kept] = currentHashes[entry];
				alive[kept] = true;
				kept++;
			} else if (current != null)
				current.drop(dropped++, entry);
		keys.truncate(kept);
		values.truncate(kept);
		currentHashes.truncate(kept);
		alive.truncate(kept);
	}

	/** Maps `key` to `value`, replacing what an equal key mapped to. */
	public function set(key:K, value:V):Void {
		var keys = keySlots, values = valueSlots, currentHashes = hashes, alive = live, currentBuckets = buckets;
		if (currentBuckets == null) {
			keys = [];
			values = [];
			currentHashes = [];
			alive = [];
			currentBuckets = [];
			currentBuckets.resize(32);
			keySlots = keys;
			valueSlots = values;
			hashes = currentHashes;
			live = alive;
			buckets = currentBuckets;
		}
		if (keys == null || values == null || currentHashes == null || alive == null) throw "Invalid map storage";
		// One probe finds the key, or where it goes: the first removed entry's bucket on the way, else the empty one.
		var hash = bucketHash(Hashing.hash(key)),
			mask = currentBuckets.length - 2,
			at = (hash << 1) & mask,
			vacant = -1,
			slot = currentBuckets[at];
		while (slot != 0) {
			if (slot > 0) {
				if (currentBuckets[at + 1] == hash && Hashing.keyEquals(keys[slot - 1], key)) {
					values[slot - 1] = value;
					return;
				}
			} else if (vacant < 0)
				vacant = at;
			at = (at + 2) & mask;
			slot = currentBuckets[at];
		}
		var capacity = currentBuckets.length >> 1, tombstones = keys.length - count > count;
		if (tombstones || (occupied + 1) * 2 >= capacity) {
			if (tombstones) compact(keys, values, currentHashes, alive);
			currentBuckets = rebuild((count + 1) * 2 < capacity ? capacity : capacity * 2, alive, currentHashes);
			mask = currentBuckets.length - 2;
			at = (hash << 1) & mask;
			while (currentBuckets[at] != 0) at = (at + 2) & mask;
		} else if (vacant >= 0)
			at = vacant;
		if (currentBuckets[at] == 0) occupied++;
		currentBuckets[at] = keys.length + 1;
		currentBuckets[at + 1] = hash;
		keys.push(key);
		values.push(value);
		currentHashes.push(hash);
		alive.push(true);
		count++;
	}

	/** What `key` maps to, or null when it maps to nothing. */
	public function get(key:K):Null<V> {
		var at = bucketFor(key, bucketHash(Hashing.hash(key)));
		if (at < 0) return null;
		var currentBuckets = buckets, values = valueSlots;
		if (currentBuckets == null || values == null) throw "Invalid map storage";
		return values[currentBuckets[at] - 1];
	}

	/** Whether `key` maps to a value. */
	public function exists(key:K):Bool return bucketFor(key, bucketHash(Hashing.hash(key))) >= 0;

	/** Removes `key`. Returns whether it mapped to a value. Its entry stays in place as a tombstone. */
	public function remove(key:K):Bool {
		var at = bucketFor(key, bucketHash(Hashing.hash(key)));
		if (at < 0) return false;
		var keys = keySlots, values = valueSlots, alive = live, currentBuckets = buckets;
		if (keys == null || values == null || alive == null || currentBuckets == null) throw "Invalid map storage";
		var entry = currentBuckets[at] - 1;
		alive[entry] = false;
		__array_clear_slot(keys, entry);
		__array_clear_slot(values, entry);
		currentBuckets[at] = -1;
		count--;
		return true;
	}

	/** Removes every key. */
	public function clear():Void {
		var keys = keySlots,
			values = valueSlots,
			currentHashes = hashes,
			alive = live,
			currentBuckets = buckets,
			current = walk;
		if (current != null) walk = current.cleared();
		if (currentBuckets == null) return;
		if (keys == null || values == null || currentHashes == null || alive == null) throw "Invalid map storage";
		keys.truncate(0);
		values.truncate(0);
		currentHashes.truncate(0);
		alive.truncate(0);
		for (index in 0...currentBuckets.length) currentBuckets[index] = 0;
		occupied = 0;
		count = 0;
	}

	/** How many keys the map has. */
	public function size():Int return count;

	/** The keys, in a new array, in entry order. */
	public function keys():Array<K> {
		var keys = keySlots, alive = live;
		return keys == null || alive == null ? [] : [for (entry in 0...keys.length) if (alive[entry]) keys[entry]];
	}

	/** The values, in a new array, in the order of `keys`. */
	public function values():Array<V> {
		var values = valueSlots, alive = live;
		return values == null
			|| alive == null ? [] : [for (entry in 0...values.length) if (alive[entry]) values[entry]];
	}

	/** The record a loop's walk over the entries starts from (`MapWalkRecord`). */
	@:noCompletion public function walkRecord():MapWalkRecord {
		var current = walk ?? MapWalkRecord.create();
		walk = current;
		return current;
	}

	/** The end of the entries a loop's walk visits: keys added after it are not visited. */
	@:noCompletion public function walkEnd():Int {
		var alive = live;
		return alive == null ? 0 : alive.length;
	}

	/**
	 * The first live entry position from `from` up to `end`: -1 when none is left, -2 when the map moved its entries
	 * since the walk took `record`.
	 */
	@:noCompletion public function walkNext(record:MapWalkRecord, from:Int, end:Int):Int {
		if (!__reference_equal(record, walk)) return -2;
		var alive = live;
		if (alive == null) return -1;
		while (from < end) {
			if (alive[from]) return from;
			from++;
		}
		return -1;
	}

	/** The key at a position `walkNext` gave. */
	@:noCompletion public function walkKey(position:Int):K {
		var keys = keySlots;
		if (keys == null) throw "Invalid map storage";
		return keys[position];
	}

	/** The value at a position `walkNext` gave. */
	@:noCompletion public function walkValue(position:Int):V {
		var values = valueSlots;
		if (values == null) throw "Invalid map storage";
		return values[position];
	}

	/** The entries as a map prints them, `[key => value, ...]`, each key and value as interpolation gives it. */
	public function toString():String {
		var keys = keySlots, values = valueSlots, alive = live, output = new StringBuilder(), shown = false;
		output.append("[");
		if (keys != null && values != null && alive != null)
			for (index in 0...keys.length)
				if (alive[index]) {
					if (shown)
						output.append(", ");
					shown = true;
					output.append('${keys[index]} => ${values[index]}');
				}
		output.append("]");
		return output.toString();
	}

	/** A new map with the same keys and values. */
	public function copy():HashMap<K, V> {
		var result = new HashMap<K, V>(), keys = keySlots, values = valueSlots, alive = live;
		if (keys == null) return result;
		if (values == null || alive == null) throw "Invalid map storage";
		for (index in 0...keys.length) if (alive[index]) result.set(keys[index], values[index]);
		return result;
	}
}

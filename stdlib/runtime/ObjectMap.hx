package runtime;

import runtime.IdentityHash;
import runtime.ValueText;
import std.builtin.MapMethods.MapKeyValueIterator;
import std.collections.MapWalkRecord;

/**
 * The bucket hash of `key`: its identity hash (`runtime.IdentityHash`), which is already mixed, with the top bit set so it
 * is never 0, which marks a removed entry. The bucket comes from the low bits.
 */
internal inline function identityBucketHash<K>(key:K):Int
	return IdentityHash.of(key) | (1 << 31);

/** The buckets of a map's first table: room for four entries, as many as a new array has room for. */
internal inline final FIRST_OBJECT_BUCKETS = 8;

/**
 * A map whose keys are objects, compared by identity: two equal objects are two keys. `Map` with an object key type is
 * one. It is laid out as `std.collections.HashMap` is, hashing a key by its identity instead of its value: the entries in
 * the order they were added, with open-addressed buckets over them, and a removed entry left in place as a tombstone until
 * an insertion compacts the entries, so a loop can walk the entries where they are; a compaction or a clear during a loop
 * is recorded in the loop's `MapWalkRecord`. It is made for each layout of its arguments (`@:generic`), so an `Int`,
 * `Float`, `Bool` or struct value is stored unboxed, on every target.
 */
@:generic
@:noWarning("throw-non-exception")
class ObjectMap<K, V> {
	var keySlots:Null<Array<K>>;
	var valueSlots:Null<Array<V>>;

	/**
	 * The buckets, then the entries' hashes, as `HashMap` keeps them. A bucket is two `Int`s: its entry's position plus
	 * one (0 for an empty bucket, -1 for a removed entry's), then the entry's bucket hash. After the buckets, at
	 * `mask + 2`, each entry's bucket hash, or 0 once it is removed. A table has room for half as many entries as it has
	 * buckets, tombstones included, so a probe always reaches an empty bucket.
	 */
	var table:Null<Array<Int>>;

	/** Twice the number of buckets, less 2: masks an `Int` index into the buckets to a bucket. 0 without a table. */
	var mask:Int;

	var count:Int;

	/** The record loops over the map walk with, from the first loop. */
	var walk:Null<MapWalkRecord>;

	/** An empty map. */
	public function new() {
		keySlots = null;
		valueSlots = null;
		table = null;
		mask = 0;
		count = 0;
		walk = null;
	}

	/** The bucket of `key`, whose bucket hash is `hash`, or -1. A bucket is the index of its first `Int`. */
	inline function bucketFor(key:K, hash:Int):Int {
		var buckets = table, keys = keySlots;
		if (buckets == null || keys == null) return -1;
		var mask = this.mask, at = (hash << 1) & mask, slot = buckets[at];
		while (slot != 0) {
			if (slot > 0 && buckets[at + 1] == hash && __reference_equal(keys[slot - 1], key)) return at;
			at = (at + 2) & mask;
			slot = buckets[at];
		}
		return -1;
	}

	/**
	 * Gives the entries a table of `buckets` buckets, a power of two: `current` cleared when it has that many, else a new
	 * one. `entries` entries are in `current`'s hashes.
	 */
	function rebuild(current:Array<Int>, entries:Int, buckets:Int):Array<Int> {
		var from = mask + 2, next = current, hashesAt = buckets * 2;
		if (hashesAt == from)
			for (index in 0...from) next[index] = 0;
		else {
			next = new Array<Int>(hashesAt + (buckets >> 1));
			for (entry in 0...entries) next[hashesAt + entry] = current[from + entry];
			table = next;
			mask = hashesAt - 2;
		}
		var bucketMask = hashesAt - 2;
		for (entry in 0...entries) {
			var hash = next[hashesAt + entry];
			if (hash != 0) {
				var at = (hash << 1) & bucketMask;
				while (next[at] != 0) at = (at + 2) & bucketMask;
				next[at] = entry + 1;
				next[at + 1] = hash;
			}
		}
		return next;
	}

	/**
	 * Moves the live entries, in order, to the front, and drops the tombstones; the buckets are left for `rebuild`. A
	 * loop may be walking the map: the walk record keeps the dropped positions.
	 */
	function compact(keys:Array<K>, values:Array<V>, current:Array<Int>):Void {
		var kept = 0, dropped = 0, record = walk, hashesAt = mask + 2, entries = keys.length;
		if (record != null)
			walk = record.moved(entries - count);
		for (entry in 0...entries) {
			var hash = current[hashesAt + entry];
			if (hash != 0) {
				if (kept != entry) {
					keys[kept] = keys[entry];
					values[kept] = values[entry];
					current[hashesAt + kept] = hash;
				}
				kept++;
			} else if (record != null)
				record.drop(dropped++, entry);
		}
		for (entry in kept...entries) current[hashesAt + entry] = 0;
		keys.truncate(kept);
		values.truncate(kept);
	}

	/** Maps `key` to `value`, replacing what it mapped to. */
	public function set(key:K, value:V):Void {
		var keys = keySlots, values = valueSlots, buckets = table;
		if (buckets == null) {
			keys = [];
			values = [];
			buckets = new Array<Int>(FIRST_OBJECT_BUCKETS * 2 + (FIRST_OBJECT_BUCKETS >> 1));
			keySlots = keys;
			valueSlots = values;
			table = buckets;
			mask = FIRST_OBJECT_BUCKETS * 2 - 2;
		}
		if (keys == null || values == null) throw new std.RuntimeError(InvalidState, "Invalid map storage");
		// One probe finds the key, or where it goes: the first removed entry's bucket on the way, else the empty one.
		var hash = identityBucketHash(key), mask = this.mask, at = (hash << 1) & mask, vacant = -1, slot = buckets[at];
		while (slot != 0) {
			if (slot > 0) {
				if (buckets[at + 1] == hash && __reference_equal(keys[slot - 1], key)) {
					values[slot - 1] = value;
					return;
				}
			} else if (vacant < 0)
				vacant = at;
			at = (at + 2) & mask;
			slot = buckets[at];
		}
		var entries = keys.length, capacity = (mask + 2) >> 1, tombstones = entries - count > count;
		// The entries, tombstones included, fill at most half the buckets.
		if (tombstones || (entries + 1) * 2 > capacity) {
			if (tombstones) {
				compact(keys, values, buckets);
				entries = count;
			}
			buckets = rebuild(buckets, entries, (entries + 1) * 2 <= capacity ? capacity : capacity * 2);
			mask = this.mask;
			at = (hash << 1) & mask;
			while (buckets[at] != 0) at = (at + 2) & mask;
		} else if (vacant >= 0)
			at = vacant;
		buckets[at] = entries + 1;
		buckets[at + 1] = hash;
		buckets[mask + 2 + entries] = hash;
		keys.push(key);
		values.push(value);
		count++;
	}

	/** What `key` maps to, or null when it maps to nothing. */
	public function get(key:K):Null<V> {
		var at = bucketFor(key, identityBucketHash(key));
		if (at < 0) return null;
		var buckets = table, values = valueSlots;
		if (buckets == null || values == null) throw new std.RuntimeError(InvalidState, "Invalid map storage");
		return values[buckets[at] - 1];
	}

	/** Whether `key` maps to a value. */
	public function exists(key:K):Bool return bucketFor(key, identityBucketHash(key)) >= 0;

	/** Removes `key`. Returns whether it mapped to a value. Its entry stays in place as a tombstone. */
	public function remove(key:K):Bool {
		var at = bucketFor(key, identityBucketHash(key));
		if (at < 0) return false;
		var keys = keySlots, values = valueSlots, buckets = table;
		if (keys == null || values == null || buckets == null) throw new std.RuntimeError(InvalidState,
			"Invalid map storage");
		var entry = buckets[at] - 1;
		buckets[mask + 2 + entry] = 0;
		__array_clear_slot(keys, entry);
		__array_clear_slot(values, entry);
		buckets[at] = -1;
		count--;
		return true;
	}

	/** Removes every key. */
	public function clear():Void {
		var keys = keySlots, values = valueSlots, buckets = table, record = walk;
		if (record != null) walk = record.cleared();
		if (buckets == null) return;
		if (keys == null || values == null) throw new std.RuntimeError(InvalidState, "Invalid map storage");
		clearTable(buckets, keys.length);
		keys.truncate(0);
		values.truncate(0);
		count = 0;
	}

	/**
	 * Empties `buckets`, the table of `entries` entries, tombstones included. A map cleared and filled again keeps its
	 * table, which the most entries it ever held sized: with few entries and no tombstone, each entry's bucket is found
	 * from its hash, so a clear costs the entries, not the buckets. The probe looks for the entry's position, so it passes
	 * the buckets already emptied.
	 */
	function clearTable(buckets:Array<Int>, entries:Int):Void {
		var mask = this.mask, hashesAt = mask + 2;
		if (entries == count && entries * 8 < hashesAt) {
			for (entry in 0...entries) {
				var at = (buckets[hashesAt + entry] << 1) & mask;
				while (buckets[at] != entry + 1)
					at = (at + 2) & mask;
				buckets[at] = 0;
				buckets[at + 1] = 0;
				buckets[hashesAt + entry] = 0;
			}
		} else
			for (index in 0...hashesAt + entries) buckets[index] = 0;
	}

	/** How many keys the map has. */
	@:noCompletion public function size():Int return count;

	/** Hints at the total number of distinct keys expected; pre-sizes the table and key/value storage. */
	public function reserve(expected:Int):Void {
		if (expected <= 0 || expected > (1 << 26)) return;
		var current = table, buckets = FIRST_OBJECT_BUCKETS;
		if (current != null) {
			buckets = (mask + 2) >> 1;
			if (expected <= (buckets >> 1)) return;
		}
		while ((buckets >> 1) < expected) buckets <<= 1;
		var keys = keySlots, values = valueSlots;
		if (keys == null || values == null) {
			keys = [];
			values = [];
			keySlots = keys;
			valueSlots = values;
		}
		if (current == null) {
			table = new Array<Int>(buckets * 2 + (buckets >> 1));
			mask = buckets * 2 - 2;
		} else {
			rebuild(current, keys.length, buckets);
		}
		std.builtin.ArrayMethods.reserve(keys, expected);
		std.builtin.ArrayMethods.reserve(values, expected);
	}

	/** The keys, in a new array, in entry order. */
	@:noCompletion public function keyArray():Array<K> {
		var keys = keySlots, buckets = table, hashesAt = mask + 2;
		if (keys == null || buckets == null) return [];
		return keys.length == count
			? keys.copy() : [for (entry in 0...keys.length) if (buckets[hashesAt + entry] != 0) keys[entry]];
	}

	/** The values, in a new array, in the order of `keyArray`. */
	@:noCompletion public function valueArray():Array<V> {
		var values = valueSlots, buckets = table, hashesAt = mask + 2;
		if (values == null || buckets == null) return [];
		return values.length == count ? values.copy() : [
			for (entry in 0...values.length) if (buckets[hashesAt + entry] != 0) values[entry]
		];
	}

	/** The keys, as they were when it was called. */
	public function keys():Iterator<K>
		return keyArray().iterator();

	/** The values, as they were when it was called. */
	public function iterator():Iterator<V>
		return valueArray().iterator();

	/** Each key with its value, for `for (key => value in map)`: the keys when it was called, each value when reached. */
	public function keyValueIterator():KeyValueIterator<K, V>
		return MapKeyValueIterator(keys(), (key:K) -> (cast get(key):V));

	/**
	 * Whether the entries are where they were when a walk took `record`. A walk holds the map's record unless the map
	 * moved its entries since, which recorded the move in it. Threads that only read the map may each take the first
	 * record at once (`walkRecord`): the map keeps one, and the others, which no move is ever recorded in, still give
	 * the positions as they are.
	 */
	inline function walkHolds(record:MapWalkRecord):Bool
		return __reference_equal(record, walk) || record.successor() == null;

	/** The record a loop's walk over the entries starts from (`MapWalkRecord`). */
	@:noCompletion public function walkRecord():MapWalkRecord {
		var current = walk ?? MapWalkRecord.create();
		walk = current;
		return current;
	}

	/** The end of the entries a loop's walk visits: keys added after it are not visited. */
	@:noCompletion public function walkEnd():Int {
		var keys = keySlots;
		return keys == null ? 0 : keys.length;
	}

	/**
	 * The first live entry position from `from` up to `end`: -1 when none is left, -2 when the map moved its entries
	 * since the walk took `record`.
	 */
	@:noCompletion public function walkNext(record:MapWalkRecord, from:Int, end:Int):Int {
		if (!walkHolds(record)) return -2;
		var buckets = table;
		if (buckets == null) return -1;
		var hashesAt = mask + 2;
		while (from < end) {
			if (buckets[hashesAt + from] != 0) return from;
			from++;
		}
		return -1;
	}

	/** The key at a position `walkNext` gave. */
	@:noCompletion public function walkKey(position:Int):K {
		var keys = keySlots;
		if (keys == null) throw new std.RuntimeError(InvalidState, "Invalid map storage");
		return keys[position];
	}

	/** The value at a position `walkNext` gave. */
	@:noCompletion public function walkValue(position:Int):V {
		var values = valueSlots;
		if (values == null) throw new std.RuntimeError(InvalidState, "Invalid map storage");
		return values[position];
	}

	/** The map as `[key => value, ...]`. */
	public function toString():String
		return ValueText.ofEntries(keyArray().iterator(), valueArray().iterator());

	/** A new map with the same keys and values, and the same entries and buckets. */
	public function copy():ObjectMap<K, V> {
		var result = new ObjectMap<K, V>(), keys = keySlots, values = valueSlots, buckets = table;
		if (buckets == null) return result;
		if (keys == null || values == null) throw new std.RuntimeError(InvalidState, "Invalid map storage");
		result.keySlots = keys.copy();
		result.valueSlots = values.copy();
		result.table = buckets.copy();
		result.mask = mask;
		result.count = count;
		return result;
	}
}

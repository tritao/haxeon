package std.collections;

import std.Hashing;
import std.text.StringBuilder;

/**
 * The bucket hash of a key's `Hashing.hash`: multiplied by the golden ratio and folded, so keys whose hashes differ only
 * in their high bits (multiples of a power of two, or a hash that does not mix) still spread over the buckets. Its top
 * bit is set, so it is never 0, which marks a removed entry's hash, and a bucket holding it is negative; the bucket comes from
 * the low bits.
 */
internal inline function bucketHash(hash:Int):Int {
	var mixed = hash * -1640531535;
	return (mixed ^ (mixed >>> 16)) | 0x80000000;
}

/**
 * Puts entry `entry`, of bucket hash `hash`, in the first empty bucket of its probe in `buckets`, a table of `mask + 1`
 * buckets.
 */
internal inline function placeEntry(buckets:Array<Int>, mask:Int, hash:Int, entry:Int):Void {
	var at = hash & mask;
	while (buckets[at] != 0)
		at = (at + 1) & mask;
	buckets[at] = (hash & ~mask) | (entry + 1);
}

/**
 * The entries a map keeps without a table, tombstones included: as many as a new array has room for. A lookup compares the
 * key with each of them.
 */
internal inline final SMALL_ENTRIES = 4;

/** The buckets of a map's first table, made when it outgrows `SMALL_ENTRIES`: room for eight entries. */
internal inline final FIRST_BUCKETS = 16;

// The rounded table takes three 32-bit words per entry and its byte length must fit in an Int.
internal inline function canReserve(expected:Int):Bool
	return expected > SMALL_ENTRIES && expected <= (1 << 27);

/**
 * A map whose keys are compared by value, through their `Hashable` conformance: two equal keys are one key. Entries are
 * kept in the order they were added, with open-addressed buckets over them. A removed entry stays in place, cleared, as
 * a tombstone until an insertion compacts the entries, so removal never moves an entry and a loop can walk the entries
 * where they are; a compaction or a clear during a loop is recorded in the loop's `MapWalkRecord`. A full table compacts
 * in place when more than half of its entries are tombstones, and grows otherwise, keeping memory bounded while
 * amortizing each compaction over at least half the table's entries.
 *
 * `HashMap` is made for each layout of its arguments (`@:generic`), so its keys and values are in arrays of their own types:
 * an `Int`, `Float`, `Bool` or struct value is stored unboxed, on every target. Every reference value type (a class, a
 * `String`, an array) shares one class, its values held as `runtime.SharedReference`. A map has two arrays from its first
 * key, the keys and the values; up to `SMALL_ENTRIES` entries it finds a key by comparing it with each, and past them it
 * adds one table of `Int`s for the buckets and hashes.
 */
@:generic
@:allow(std.collections.HashMapKeyValueIterator)
class HashMap<K:Hashable, V> {
	var keySlots:Null<Array<K>>;
	var valueSlots:Null<Array<V>>;

	/**
	 * The buckets, then the entries' hashes. A bucket is one `Int`: 0 while empty; its entry's position plus one in the
	 * bits `mask` covers, with the bits of the entry's bucket hash above them, so a probe rejects almost every other key
	 * in the one read, without reading the entries. Removing an entry empties its bucket and moves back the buckets whose
	 * probe passed it (`remove`). After the buckets, at `mask + 1`, each entry's bucket hash, or 0 once it is
	 * removed: a walk reads which entries are live there, and a rebuild reads the hashes. A table has room for half as many
	 * entries as it has buckets, tombstones included, so a probe always reaches an empty bucket, and an entry's position
	 * plus one fits `mask`'s bits. Null until the map outgrows `SMALL_ENTRIES` or reserves a table.
	 */
	var table:Null<Array<Int>>;

	/**
	 * With a table, the number of buckets, less 1: masks an index or a hash to a bucket. Without one, a bit per entry, set
	 * while the entry is live; a removed entry's bit is clear.
	 */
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

	/** The bucket of `key`'s entry in a map with a table, `buckets`, or -1. */
	inline function bucketFor(buckets:Array<Int>, key:K):Int {
		var keys = keySlots;
		if (keys == null) return -1;
		var hash = bucketHash(Hashing.hash(key)), mask = this.mask;
		if ((cast mask:UInt32) >= (cast buckets.length:UInt32)) return -1;
		// With `mask`'s bits set, a bucket whose entry's bucket hash has `hash`'s bits above them is `tag`.
		var tag = hash | mask, at = hash & mask, bucket = buckets[at];
		while (bucket != 0) {
			if (bucket | mask == tag && Hashing.keyEquals(keys[(bucket & mask) - 1], key)) return at;
			at = (at + 1) & mask;
			bucket = buckets[at];
		}
		return -1;
	}

	/** The position of `key`'s entry in a map with a table, `buckets`, or -1. */
	inline function entryFor(buckets:Array<Int>, key:K):Int {
		var keys = keySlots;
		if (keys == null) return -1;
		var hash = bucketHash(Hashing.hash(key)), mask = this.mask;
		if ((cast mask:UInt32) >= (cast buckets.length:UInt32)) return -1;
		var tag = hash | mask, at = hash & mask, bucket = buckets[at];
		while (bucket != 0) {
			if (bucket | mask == tag) {
				var entry = (bucket & mask) - 1;
				if (Hashing.keyEquals(keys[entry], key)) return entry;
			}
			at = (at + 1) & mask;
			bucket = buckets[at];
		}
		return -1;
	}

	/** The position of `key`'s entry in a map without a table, or -1. */
	function smallEntry(key:K):Int {
		var keys = keySlots;
		if (keys == null) return -1;
		var live = mask;
		for (entry in 0...keys.length)
			if ((live >> entry) & 1 != 0 && Hashing.keyEquals(keys[entry], key)) return entry;
		return -1;
	}

	/** Whether the entry at `position` is live, not a tombstone. */
	inline function liveAt(position:Int):Bool {
		var buckets = table;
		return buckets == null ? (mask >> position) & 1 != 0 : buckets[mask + 1 + position] != 0;
	}

	/** Hints at the total number of distinct keys, including space for the keys and values. */
	public function reserve(expected:Int):Void {
		if (!canReserve(expected)) return;
		reserveTable(expected);
		var keys = keySlots, values = valueSlots;
		if (keys == null || values == null) {
			keys = [];
			values = [];
			keySlots = keys;
			valueSlots = values;
		}
		// The bootstrap compiler can call the library function before it knows the array method.
		std.builtin.ArrayMethods.reserve(keys, expected);
		std.builtin.ArrayMethods.reserve(values, expected);
	}

	/**
	 * Hints at the total number of distinct keys expected. Only the hash table is reserved.
	 * Key and value arrays still grow with insertions. Small hints and hints too large for
	 * the table's signed byte length are ignored. Never shrinks an existing table.
	 */
	public function reserveTable(expected:Int):Void {
		if (!canReserve(expected)) return;
		var current = table, slots = FIRST_BUCKETS;
		if (current != null) {
			slots = mask + 1;
			if (expected <= (slots >> 1)) return;
		}
		while ((slots >> 1) < expected) slots <<= 1;
		var keys = keySlots;
		if (current == null)
			addTable(keys, slots);
		else
			growTable(current, keys == null ? 0 : keys.length, slots);
	}

	/** Promotes a small map in place, keeping entry positions even across removals. */
	function addTable(keys:Null<Array<K>>, slots:Int):Array<Int> {
		var buckets = Array<Int>(slots + (slots >> 1)), nextMask = slots - 1;
		if (keys != null)
			for (entry in 0...keys.length) {
				if ((mask >> entry) & 1 == 0) continue;
				var hash = bucketHash(Hashing.hash(keys[entry]));
				buckets[slots + entry] = hash;
				placeEntry(buckets, nextMask, hash, entry);
			}
		table = buckets;
		mask = nextMask;
		return buckets;
	}

	/** A larger table keeps entry positions, including any tombstones a walk may still visit. */
	function growTable(current:Array<Int>, entries:Int, buckets:Int):Array<Int> {
		var from = mask + 1, next = Array<Int>(buckets + (buckets >> 1)), nextMask = buckets - 1;
		for (entry in 0...entries) {
			var hash = current[from + entry];
			next[buckets + entry] = hash;
			if (hash != 0) placeEntry(next, nextMask, hash, entry);
		}
		table = next;
		mask = nextMask;
		return next;
	}

	/**
	 * Moves live entries to the front in order, recording dropped positions for any active walk.
	 * Rebuild the bucket prefix as we go. The unread hashes follow it and kept never exceeds entry.
	 */
	function compact(keys:Array<K>, values:Array<V>, current:Null<Array<Int>>):Void {
		var kept = 0, dropped = 0, record = walk, tableMask = mask, hashesAt = tableMask + 1, entries = keys.length;
		if (record != null)
			walk = record.moved(entries - count);
		if (current != null)
			for (index in 0...hashesAt) current[index] = 0;
		for (entry in 0...entries) {
			var hash = current == null ? (tableMask >> entry) & 1 : current[hashesAt + entry];
			if (hash != 0) {
				if (kept != entry) {
					keys[kept] = keys[entry];
					values[kept] = values[entry];
					if (current != null) current[hashesAt + kept] = hash;
				}
				if (current != null) placeEntry(current, tableMask, hash, kept);
				kept++;
			} else if (record != null)
				record.drop(dropped++, entry);
		}
		// Slots past the new length are overwritten by set before they can be read.
		if (current == null) mask = (1 << kept) - 1;
		keys.truncate(kept);
		values.truncate(kept);
	}

	/** Maps `key` to `value`, replacing what an equal key mapped to. */
	public function set(key:K, value:V):Void
		setEntry(key, value, true);

	/** Maps `key` to `value` only when absent. Returns whether `key` was added. */
	internal function setIfAbsent(key:K, value:V):Bool
		return setEntry(key, value, false);

	inline function setEntry(key:K, value:V, overwrite:Bool):Bool {
		var keys = keySlots, values = valueSlots, buckets = table;
		if (keys == null || values == null) {
			keys = [];
			values = [];
			keySlots = keys;
			valueSlots = values;
		}
		if (buckets == null) {
			var entry = smallEntry(key);
			if (entry >= 0) {
				if (overwrite)
					values[entry] = value;
				return false;
			}
			if (keys.length == SMALL_ENTRIES && count < SMALL_ENTRIES)
				compact(keys, values, null);
			if (keys.length < SMALL_ENTRIES) {
				mask |= 1 << keys.length;
				keys.push(key);
				values.push(value);
				count++;
				return true;
			}
			buckets = addTable(keys, FIRST_BUCKETS);
		}
		// One probe finds the key, or the empty bucket where it goes.
		var hash = bucketHash(Hashing.hash(key)), mask = this.mask;
		if ((cast mask:UInt32) >= (cast buckets.length:UInt32)) return false;
		var at = hash & mask, bucket = buckets[at];
		while (bucket != 0) {
			if (bucket | mask == hash | mask) {
				var entry = (bucket & mask) - 1;
				if (Hashing.keyEquals(keys[entry], key)) {
					if (overwrite)
						values[entry] = value;
					return false;
				}
			}
			at = (at + 1) & mask;
			bucket = buckets[at];
		}
		var entries = keys.length, capacity = (mask + 1) >> 1;
		// The entries, tombstones included, fill at most half the buckets.
		if (entries + 1 > capacity) {
			// Compact in place once more than half the entries are tombstones, keeping steady-state memory bounded and
			// amortizing each compaction over at least half the table's capacity.
			if (entries - count > count) {
				compact(keys, values, buckets);
				entries = count;
			} else {
				buckets = growTable(buckets, entries, (mask + 1) * 2);
				mask = this.mask;
			}
			placeEntry(buckets, mask, hash, entries);
		} else
			buckets[at] = (hash & ~mask) | (entries + 1);
		buckets[mask + 1 + entries] = hash;
		keys.push(key);
		values.push(value);
		count++;
		return true;
	}

	/** What `key` maps to, or null when it maps to nothing. */
	public function get(key:K):Null<V> {
		var buckets = table, values = valueSlots;
		if (values == null) return null;
		if (buckets == null) {
			var entry = smallEntry(key);
			return entry < 0 ? null : values[entry];
		}
		var entry = entryFor(buckets, key);
		return entry < 0 ? null : values[entry];
	}

	/** Whether `key` maps to a value. */
	public function exists(key:K):Bool {
		var buckets = table;
		return buckets == null ? smallEntry(key) >= 0 : entryFor(buckets, key) >= 0;
	}

	/** Removes `key`. Returns whether it mapped to a value. Its entry stays in place as a tombstone. */
	public function remove(key:K):Bool {
		var keys = keySlots, values = valueSlots, buckets = table;
		if (keys == null || values == null) return false;
		var entry = -1;
		if (buckets == null) {
			entry = smallEntry(key);
			if (entry < 0) return false;
			mask &= ~(1 << entry);
		} else {
			var at = bucketFor(buckets, key);
			if (at < 0) return false;
			var mask = this.mask;
			if ((cast mask:UInt32) >= (cast buckets.length:UInt32)) return false;
			entry = (buckets[at] & mask) - 1;
			// The bucket is emptied by moving back each following bucket whose probe passes it, so no probe needs a marker
			// for a removed entry. Written here, as each specialization of a method of its own costs every program that.
			var hole = at, next = (at + 1) & mask, bucket = buckets[next];
			while (bucket != 0) {
				var home = buckets[mask + (bucket & mask)] & mask;
				if (((next - home) & mask) >= ((next - hole) & mask)) {
					buckets[hole] = bucket;
					hole = next;
				}
				next = (next + 1) & mask;
				bucket = buckets[next];
			}
			buckets[hole] = 0;
			buckets[mask + 1 + entry] = 0;
		}
		__array_clear_slot(keys, entry);
		__array_clear_slot(values, entry);
		count--;
		return true;
	}

	/** Removes every key. */
	public function clear():Void {
		var keys = keySlots, values = valueSlots, buckets = table, record = walk;
		if (record != null) walk = record.cleared();
		if (keys == null || values == null) return;
		if (buckets != null)
			clearTable(buckets, keys.length);
		else
			mask = 0;
		keys.truncate(0);
		values.truncate(0);
		count = 0;
	}

	/**
	 * Empties `buckets`, the table of `entries` entries, tombstones included. A map cleared and filled again keeps its
	 * table, which the most entries it ever held sized: with few entries and no tombstone, each entry's bucket is found
	 * from its hash, as `remove` finds it, so a clear costs the entries, not the buckets. The probe looks for the entry's
	 * position, so it passes the buckets already emptied.
	 */
	function clearTable(buckets:Array<Int>, entries:Int):Void {
		var mask = this.mask, hashesAt = mask + 1;
		if (entries == count && entries * 4 < hashesAt) {
			for (entry in 0...entries) {
				var at = buckets[hashesAt + entry] & mask;
				while (buckets[at] & mask != entry + 1)
					at = (at + 1) & mask;
				buckets[at] = 0;
				buckets[hashesAt + entry] = 0;
			}
		} else
			for (index in 0...hashesAt + entries) buckets[index] = 0;
	}

	/** How many keys the map has. */
	public function size():Int return count;

	/** The next live entry of a snapshot. The caller takes exactly `count` entries without mutating the map. */
	inline function nextLive(entry:Int):Int {
		while (!liveAt(entry)) entry++;
		return entry;
	}

	/** The keys, in a new array, in entry order. */
	public function keys():Array<K> {
		var keys = keySlots;
		if (keys == null) return [];
		if (keys.length == count) return keys.copy();
		var entry = 0;
		return [for (_ in 0...count) {
			entry = nextLive(entry);
			keys[entry++];
		}];
	}

	/** The values, in a new array, in the order of `keys`. */
	public function values():Array<V> {
		var values = valueSlots;
		if (values == null) return [];
		if (values.length == count) return values.copy();
		var entry = 0;
		return [for (_ in 0...count) {
			entry = nextLive(entry);
			values[entry++];
		}];
	}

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
		if (buckets == null) {
			var live = mask;
			while (from < end) {
				if ((live >> from) & 1 != 0) return from;
				from++;
			}
			return -1;
		}
		var hashesAt = mask + 1;
		while (from < end) {
			if (buckets[hashesAt + from] != 0) return from;
			from++;
		}
		return -1;
	}

	/** The key at a position `walkNext` gave. */
	@:noCompletion public function walkKey(position:Int):K {
		var keys = keySlots;
		if (keys == null) throw Exception("Invalid map storage");
		return keys[position];
	}

	/** The value at a position `walkNext` gave. */
	@:noCompletion public function walkValue(position:Int):V {
		var values = valueSlots;
		if (values == null) throw Exception("Invalid map storage");
		return values[position];
	}

	/** The entries as a map prints them, `[key => value, ...]`, each key and value as interpolation gives it. */
	public function toString():String {
		var keys = keySlots, values = valueSlots, output = StringBuilder(), shown = false;
		output.append("[");
		if (keys != null && values != null)
			for (index in 0...keys.length)
				if (liveAt(index)) {
					if (shown)
						output.append(", ");
					shown = true;
					output.append('${keys[index]} => ${values[index]}');
				}
		output.append("]");
		return output.toString();
	}

	/** A new map with the same entries in the same order. Empty copies start without storage. */
	public function copy():HashMap<K, V> {
		var result = HashMap<K, V>(), keys = keySlots, values = valueSlots, buckets = table;
		if (count == 0 || keys == null || values == null) return result;
		result.keySlots = keys.copy();
		result.valueSlots = values.copy();
		result.table = buckets == null ? null : buckets.copy();
		result.mask = mask;
		result.count = count;
		return result;
	}
}

/**
 * The entries of a `HashMap` as Haxe's `KeyValueIterator` gives them: the keys as they were when it was made, each with
 * its value when `next()` reaches it, so a loop may change the map; a key removed by then gives null. It copies the
 * entries' keys and hashes, so the keys it gives are the ones live when it was made; while the map has not moved its
 * entries and an entry is still live, its value is read where it is, without a lookup.
 */
@:generic
@:noCompletion class HashMapKeyValueIterator<K:Hashable, V> {
	final record:MapWalkRecord;
	final keys:Array<K>;

	/** The entries' bucket hashes when it was made (1 for a map without a table): 0 for an entry removed by then. */
	final hashes:Array<Int>;

	var position:Int;

	/** An iterator over the entries of `map`. */
	public function new(final map:HashMap<K, V>) {
		record = map.walkRecord();
		var keys = map.keySlots, buckets = map.table, hashesAt = map.mask + 1;
		if (keys == null) {
			this.keys = [];
			hashes = [];
		} else {
			this.keys = keys.copy();
			hashes = buckets != null ? buckets.slice(hashesAt, hashesAt + keys.length) : [
				for (entry in 0...keys.length) map.liveAt(entry) ? 1 : 0
			];
		}
		position = 0;
	}

	/** Whether `next()` has an entry to give. */
	public function hasNext():Bool {
		var at = position, end = hashes.length;
		while (at < end && hashes[at] == 0) at++;
		position = at;
		return at < end;
	}

	/** The next entry; call it only after `hasNext()` answered true. */
	public function next():{key:K, value:V} {
		var at = position++, key = keys[at], buckets = map.table, values = map.valueSlots;
		if (map.walkHolds(record) && values != null) {
			if (buckets != null) {
				if (buckets[map.mask + 1 + at] != 0)
					return {key: key, value: values[at]};
			} else if ((map.mask >> at) & 1 != 0)
				return {key: key, value: values[at]};
		}
		return {key: key, value: (cast map.get(key): V)};
	}
}

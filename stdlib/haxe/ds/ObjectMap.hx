package haxe.ds;

import runtime.ValueText;
import std.collections.MapWalkRecord;

#if !wasm
@:hlNative("std", "hoalloc")
internal extern function objectMapAlloc():hl.Abstract<"hl_obj_map">;

@:hlNative("std", "hoset")
internal extern function objectMapSet<K, V>(map:hl.Abstract<"hl_obj_map">, key:K, value:V):Void;

@:hlNative("std", "hoget")
internal extern function objectMapGet<K, V>(map:hl.Abstract<"hl_obj_map">, key:K):Null<V>;

@:hlNative("std", "hoexists")
internal extern function objectMapExists<K>(map:hl.Abstract<"hl_obj_map">, key:K):Bool;

@:hlNative("std", "horemove")
internal extern function objectMapRemove<K>(map:hl.Abstract<"hl_obj_map">, key:K):Bool;

@:hlNative("std", "hokeys")
internal extern function objectMapKeys(map:hl.Abstract<"hl_obj_map">):Array<Dynamic>;

@:hlNative("std", "hovalues")
internal extern function objectMapValues(map:hl.Abstract<"hl_obj_map">):Array<Dynamic>;

@:hlNative("std", "hoclear")
internal extern function objectMapClear(map:hl.Abstract<"hl_obj_map">):Void;

@:hlNative("std", "hocopy")
internal extern function objectMapCopy(map:hl.Abstract<"hl_obj_map">):hl.Abstract<"hl_obj_map">;

@:hlNative("std", "hosize")
internal extern function objectMapSize(map:hl.Abstract<"hl_obj_map">):Int;

@:hlNative("std", "howalk")
internal extern function objectMapWalk(map:hl.Abstract<"hl_obj_map">):MapWalkRecord;

@:hlNative("std", "hoend")
internal extern function objectMapEnd(map:hl.Abstract<"hl_obj_map">):Int;

@:hlNative("std", "honext")
internal extern function objectMapNext(map:hl.Abstract<"hl_obj_map">, record:MapWalkRecord, from:Int, end:Int):Int;

@:hlNative("std", "hokey")
internal extern function objectMapKey<K>(map:hl.Abstract<"hl_obj_map">, position:Int):K;

@:hlNative("std", "hovalue")
internal extern function objectMapValue<V>(map:hl.Abstract<"hl_obj_map">, position:Int):V;

#end

/** A map whose keys are objects, compared by identity: two equal objects are two keys. `Map` with an object key type is one. */
class ObjectMap<K, V> {
	#if wasm
	// Wasm references have no stable identity hash. A removed entry stays in place, cleared, as a tombstone until an
	// insertion compacts the entries, so removal never moves an entry; a compaction or a clear during a loop is recorded
	// in the loop's walk record.
	final keyStorage:Array<K> = [];
	final valueStorage:Array<V> = [];
	final live:Array<Bool> = [];
	var count = 0;
	var walk:Null<MapWalkRecord> = null;

	/** An empty map. */
	public function new() {}

	function indexOf(key:K):Int {
		for (index in 0...keyStorage.length)
			if (live[index] && __reference_equal(keyStorage[index], key))
				return index;
		return -1;
	}

	/** Maps `key` to `value`, replacing what it mapped to. */
	public function set(key:K, value:V):Void {
		var index = indexOf(key);
		if (index >= 0) {
			valueStorage[index] = value;
			return;
		}
		if (keyStorage.length - count > count) {
			var kept = 0, dropped = 0, current = walk;
			if (current != null)
				walk = current.moved(keyStorage.length - count);
			for (entry in 0...keyStorage.length)
				if (live[entry]) {
					keyStorage[kept] = keyStorage[entry];
					valueStorage[kept] = valueStorage[entry];
					live[kept] = true;
					kept++;
				} else if (current != null)
					current.drop(dropped++, entry);
			keyStorage.truncate(kept);
			valueStorage.truncate(kept);
			live.truncate(kept);
		}
		keyStorage.push(key);
		valueStorage.push(value);
		live.push(true);
		count++;
	}

	/** What `key` maps to, or null when it maps to nothing. */
	public function get(key:K):Null<V> {
		var index = indexOf(key);
		return index < 0 ? null : valueStorage[index];
	}

	/** Whether `key` maps to a value. */
	public function exists(key:K):Bool
		return indexOf(key) >= 0;

	/** The keys, in a new array. */
	@:noCompletion public function keyArray():Array<K>
		return [for (index in 0...keyStorage.length) if (live[index]) keyStorage[index]];

	/** The values, in a new array, in the order of `keyArray`. */
	@:noCompletion public function valueArray():Array<V>
		return [for (index in 0...valueStorage.length) if (live[index]) valueStorage[index]];

	/** Removes every key. */
	public function clear():Void {
		keyStorage.truncate(0);
		valueStorage.truncate(0);
		live.truncate(0);
		count = 0;
		var current = walk;
		if (current != null)
			walk = current.cleared();
	}

	/** How many keys the map has. */
	@:noCompletion public function size():Int
		return count;

	/** The map as `[key => value, ...]`. */
	public function toString():String
		return ValueText.ofEntries(keyArray().iterator(), valueArray().iterator());

	/** Removes `key`. Returns whether it mapped to a value. */
	public function remove(key:K):Bool {
		var index = indexOf(key);
		if (index < 0)
			return false;
		live[index] = false;
		__array_clear_slot(keyStorage, index);
		__array_clear_slot(valueStorage, index);
		count--;
		return true;
	}

	/** The record a loop's walk over the entries starts from (`MapWalkRecord`). */
	@:noCompletion public function walkRecord():MapWalkRecord {
		var current = walk ?? MapWalkRecord.create();
		walk = current;
		return current;
	}

	/** The end of the entries a loop's walk visits: keys added after it are not visited. */
	@:noCompletion public function walkEnd():Int
		return live.length;

	/**
	 * The first live entry position from `from` up to `end`: -1 when none is left, -2 when the map moved its entries
	 * since the walk took `record`.
	 */
	@:noCompletion public function walkNext(record:MapWalkRecord, from:Int, end:Int):Int {
		if (!__reference_equal(record, walk))
			return -2;
		while (from < end) {
			if (live[from])
				return from;
			from++;
		}
		return -1;
	}


	/** The key at a position `walkNext` gave. */
	@:noCompletion public function walkKey(position:Int):K
		return keyStorage[position];

	/** The value at a position `walkNext` gave. */
	@:noCompletion public function walkValue(position:Int):V
		return valueStorage[position];
	#else
	// Replaced only by `copy`, on the map it has just made.
	var handle:hl.Abstract<"hl_obj_map">;

	/** An empty map. */
	public function new()
		handle = objectMapAlloc();

	/** Maps `key` to `value`, replacing what it mapped to. */
	public function set(key:K, value:V):Void
		objectMapSet(handle, key, value);

	/** What `key` maps to, or null when it maps to nothing. */
	public function get(key:K):Null<V>
		return objectMapGet(handle, key);

	/** Whether `key` maps to a value. */
	public function exists(key:K):Bool
		return objectMapExists(handle, key);

	/** The keys, in a new array. */
	@:noCompletion public function keyArray():Array<K> {
		var result:Array<K> = [], record = objectMapWalk(handle), end = objectMapEnd(handle), position = 0;
		while (true) {
			position = objectMapNext(handle, record, position, end);
			if (position < 0)
				break;
			result.push(objectMapKey(handle, position));
			position++;
		}
		return result;
	}

	/** The values, in a new array, in the order of `keyArray`. */
	@:noCompletion public function valueArray():Array<V> {
		var result:Array<V> = [], record = objectMapWalk(handle), end = objectMapEnd(handle), position = 0;
		while (true) {
			position = objectMapNext(handle, record, position, end);
			if (position < 0)
				break;
			result.push(objectMapValue(handle, position));
			position++;
		}
		return result;
	}

	/** Removes every key. */
	public function clear():Void
		objectMapClear(handle);

	/** How many keys the map has. */
	@:noCompletion public function size():Int
		return objectMapSize(handle);

	/** The map as `[key => value, ...]`. */
	public function toString():String
		return ValueText.ofEntries(objectMapKeys(handle).iterator(), objectMapValues(handle).iterator());

	/** Removes `key`. Returns whether it mapped to a value. */
	public function remove(key:K):Bool
		return objectMapRemove(handle, key);

	/** The record a loop's walk over the entries starts from (the VM's, in maps.c). */
	@:noCompletion public function walkRecord():MapWalkRecord
		return objectMapWalk(handle);

	/** The end of the entries a loop's walk visits: keys added after it are not visited. */
	@:noCompletion public function walkEnd():Int
		return objectMapEnd(handle);

	/**
	 * The first live entry position from `from` up to `end`: -1 when none is left, -2 when the map moved its entries
	 * since the walk took `record`.
	 */
	@:noCompletion public function walkNext(record:MapWalkRecord, from:Int, end:Int):Int
		return objectMapNext(handle, record, from, end);

	/** The key at a position `walkNext` gave. */
	@:noCompletion public function walkKey(position:Int):K
		return objectMapKey(handle, position);

	/** The value at a position `walkNext` gave. */
	@:noCompletion public function walkValue(position:Int):V
		return objectMapValue(handle, position);
	#end

	/** The keys, as they were when it was called. */
	public function keys():Iterator<K>
		return keyArray().iterator();

	/** The values, as they were when it was called. */
	public function iterator():Iterator<V>
		return valueArray().iterator();

	/** Each key with its value, for `for (key => value in map)`. The keys are those when it was called. */
	public function keyValueIterator():KeyValueIterator<K, V> {
		var snapshot = keys();
		return {hasNext: () -> snapshot.hasNext(),
			next: () -> {
				var key = snapshot.next();
				var value:V = cast get(key);
				return {key: key, value: value};
			}
		};
	}

	/** A new map with the same keys and values. */
	public function copy():ObjectMap<K, V> {
		var result = new ObjectMap<K, V>();
		#if wasm
		for (key in keys())
			result.set(key, cast get(key));
		#else
		// The VM copies the table as it is, in one step, instead of a key array and a store per entry.
		result.handle = objectMapCopy(handle);
		#end
		return result;
	}
}

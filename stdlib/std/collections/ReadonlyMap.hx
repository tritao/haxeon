package std.collections;

/**
 * A map seen only to read: no member adds, replaces or removes an entry, and it does not convert back to a `Map<K, V>`. A
 * `Map<K, V>` converts to it implicitly and without a copy, so a holder can hand out its own map instead of a defensive
 * `copy()`. It is a view and not a snapshot: whoever holds the map still changes what the view reads. Use `copy()` for a map
 * of one's own.
 *
 * It is the map itself at runtime, so making one allocates nothing, a lookup is the map's, and a `for` loop over it is the loop
 * over the map.
 */
@:forward(get, exists, keys, values, iterator, keyValueIterator, keyArray, valueArray, copy, size)
@:arrayAccess
abstract ReadonlyMap<K, V>(Map<K, V>) from Map<K, V> {
	/** `map` as a read-only view, without a copy: the implicit conversion, by name. */
	public static inline function fromMap<K, V>(map:Map<K, V>):ReadonlyMap<K, V>
		return map;

	/** Whether there are no entries. */
	public inline function isEmpty():Bool
		return this.size() == 0;

	/** The entries as a map prints: `[key => value, ...]`. */
	public inline function toString():String
		return this.toString();
}

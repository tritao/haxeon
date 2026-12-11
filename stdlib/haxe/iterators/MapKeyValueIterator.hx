package haxe.iterators;

import haxe.Constraints.IMap;

/**
 * Haxe's iterator over a map's entries: the keys as `keys()` lists them when it is made, each with its value read when
 * `next()` reaches it, so a loop may remove keys from the map it walks.
 */
class MapKeyValueIterator<K, V> {
	final map:IMap<K, V>;
	final keys:Iterator<K>;

	/** An iterator over the entries of `map`. */
	public function new(map:IMap<K, V>) {
		this.map = map;
		keys = map.keys();
	}

	/** Whether `next()` has an entry to give. */
	public inline function hasNext():Bool
		return keys.hasNext();

	/** The next entry; call it only after `hasNext()` answered true. */
	public function next():{key:K, value:V} {
		var key = keys.next();
		return {key: key, value: (cast map.get(key): V)};
	}
}

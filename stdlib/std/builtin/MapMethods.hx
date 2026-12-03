package std.builtin;

/**
	Map methods written in Haxe instead of built into the compiler. A call `map.name(arguments)` that the compiler does not
	implement natively is typed as `MapMethods.name(map, arguments)`, so adding a map method means adding a generic function here.
**/
class MapMethods {
	/**
		The map's entries as `{key, value}`, as Haxe's `haxe.iterators.MapKeyValueIterator` gives them: the keys as `keys()` lists
		them, each with its value read when the entry is reached.
	**/
	public static function keyValueIterator<K, V>(map:Map<K, V>):MapKeyValueIterator<K, V>
		return new MapKeyValueIterator(map.keys(), key -> (cast map.get(key):V));
}

/**
	What `map.keyValueIterator()` gives: the keys as `keys()` lists them, each with its value read when it is reached. A
	generic class cannot hold a built-in `Map` (its storage is chosen by its key and value types where the map is made), so
	the value is read through `value`.
**/
class MapKeyValueIterator<K, V> {
	final keys:Iterator<K>;
	final value:K->V;

	internal function new(keys:Iterator<K>, value:K->V) {
		this.keys = keys;
		this.value = value;
	}

	/** Whether `next()` has a value to give. */
	public inline function hasNext():Bool
		return keys.hasNext();

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():{key:K, value:V} {
		var key = keys.next();
		return {key: key, value: value(key)};
	}
}

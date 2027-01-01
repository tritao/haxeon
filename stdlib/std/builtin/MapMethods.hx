package std.builtin;

import runtime.ValueText;

/**
	The methods of `Map`, each taking the map first: `map.name(arguments)` is typed as a call of `MapMethods.name(map,
	arguments)`, and `map.name` read as a value is that function bound to `map` (ADR 0020). An `extern` one is implemented
	by the compiler; the others are written here.
 **/
class MapMethods {
	/** `map.set(key, value)`: maps `key` to `value`, in place of any value it had. */
	public static extern function set<K, V>(map:Map<K, V>, key:K, value:V):Void;

	/** `map.get(key)`: the value of `key`, or null when the map has none. */
	public static extern function get<K, V>(map:Map<K, V>, key:K):Null<V>;

	/** `map.exists(key)`: whether `key` has a value. */
	public static extern function exists<K, V>(map:Map<K, V>, key:K):Bool;

	/** `map.remove(key)`: removes `key` and its value, and gives whether there was one. */
	public static extern function remove<K, V>(map:Map<K, V>, key:K):Bool;

	/**
		`map.keys()`: the keys, in the order they were added. A `for` loop over it walks the map's entries where they are,
		as a loop over the map does: its body may change the map, a key it removes before the loop reaches it is skipped, a
		key it adds is not visited, and a clear ends the loop. Kept as a value, it gives the keys as they are when it is
		called.
	 **/
	public static extern function keys<K, V>(map:Map<K, V>):Iterator<K>;

	/** `map.values()`: the values, in the order `keys()` gives their keys; a `for` loop over it walks the map. */
	public static extern function values<K, V>(map:Map<K, V>):Iterator<V>;

	/** `map.iterator()`: `values()`, which `for (value in map)` walks. */
	public static extern function iterator<K, V>(map:Map<K, V>):Iterator<V>;

	/** `map.keyArray()`: a new array of the keys, in order: a snapshot that later changes to the map do not touch. */
	public static extern function keyArray<K, V>(map:Map<K, V>):Array<K>;

	/** `map.valueArray()`: a new array of the values, in the order `keyArray()` gives their keys. */
	public static extern function valueArray<K, V>(map:Map<K, V>):Array<V>;

	/** `map.copy()`: a new map of the same entries. */
	public static extern function copy<K, V>(map:Map<K, V>):Map<K, V>;

	/** `map.clear()`: removes every entry. */
	public static extern function clear<K, V>(map:Map<K, V>):Void;

	/** `map.size()`: the number of entries. */
	public static extern function size<K, V>(map:Map<K, V>):Int;

	/**
		`map.reserve(expected)`: hints at the total number of distinct keys expected, pre-sizing the table and storage
		where supported. Smaller or negative hints do nothing. Wasm ignores the array backing-storage hint.
	 **/
	public static inline function reserve<K, V>(map:Map<K, V>, expected:Int):Void {}

	/** `map.toString()`: `[key => value, ...]`, each key and value as interpolation gives it. */
	public static function toString<K, V>(map:Map<K, V>):String
		return ValueText.ofEntries(map.keys(), map.values());

	/**
		The map's entries as `{key, value}`, as Haxe's `haxe.iterators.MapKeyValueIterator` gives them: the keys as `keys()` lists
		them, each with its value read when the entry is reached.
	 **/
	public static function keyValueIterator<K, V>(map:Map<K, V>):MapKeyValueIterator<K, V>
		return MapKeyValueIterator(map.keys(), key -> (cast map.get(key):V));
}

/**
	What `map.keyValueIterator()` gives: the keys as `keys()` lists them, each with its value read when it is reached. A
	generic class cannot hold a built-in `Map` (its storage is chosen by its key and value types where the map is made), so
	the value is read through `value`.
 **/
class MapKeyValueIterator<K, V> {
	final value:K->V;

	internal function new(final keys:Iterator<K>, escaping value:K->V) {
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

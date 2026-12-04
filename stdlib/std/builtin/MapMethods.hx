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

	/** `map.keys()`: the keys, as they are when it is called. */
	public static extern function keys<K, V>(map:Map<K, V>):Iterator<K>;

	/** `map.values()`: the values, in the order `keys()` gives their keys. */
	public static extern function values<K, V>(map:Map<K, V>):Iterator<V>;

	/** `map.iterator()`: `values()`, which `for (value in map)` walks. */
	public static extern function iterator<K, V>(map:Map<K, V>):Iterator<V>;

	/** `map.copy()`: a new map of the same entries. */
	public static extern function copy<K, V>(map:Map<K, V>):Map<K, V>;

	/** `map.clear()`: removes every entry. */
	public static extern function clear<K, V>(map:Map<K, V>):Void;

	/** `map.size()`: the number of entries. */
	public static extern function size<K, V>(map:Map<K, V>):Int;

	/** `map.toString()`: `[key => value, ...]`, each key and value as interpolation gives it. */
	public static function toString<K, V>(map:Map<K, V>):String
		return ValueText.ofEntries(map.keys(), map.values());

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

	internal function new(keys:Iterator<K>, @:escaping value:K->V) {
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

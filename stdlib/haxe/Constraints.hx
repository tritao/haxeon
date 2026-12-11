package haxe;

/**
 * What Haxe's maps share (`haxe.ds.StringMap`, `haxe.ds.IntMap`, `haxe.ds.ObjectMap`), for code written against Haxe's
 * `haxe.Constraints.IMap`. A built-in `Map` is not one: its storage is chosen by its key and value types. Haxe's
 * `copy():IMap<K, V>` is left out: an implementation's method must match the interface's type exactly, and each map's
 * `copy` gives its own class.
 */
interface IMap<K, V> {
	/** What `key` maps to, or null when it maps to nothing. */
	function get(key:K):Null<V>;

	/** Maps `key` to `value`, replacing what it mapped to. */
	function set(key:K, value:V):Void;

	/** Whether `key` maps to a value. */
	function exists(key:K):Bool;

	/** Removes `key`. Returns whether it mapped to a value. */
	function remove(key:K):Bool;

	/** The keys, as they were when it was called. */
	function keys():Iterator<K>;

	/** The values, as they were when it was called. */
	function iterator():Iterator<V>;

	/** Each key with its value, for `for (key => value in map)`. The keys are those when it was called. */
	function keyValueIterator():KeyValueIterator<K, V>;

	/** The map as `[key => value, ...]`. */
	function toString():String;

	/** Removes every key. */
	function clear():Void;
}

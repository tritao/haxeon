package haxe.ds;

import haxe.Constraints.IMap;
import haxe.iterators.MapKeyValueIterator;
import std.collections.HashMap;

/**
 * Haxe's map of `String` keys, written in Haxe over `HashMap`: each `StringMap<V>` is a class of its own (`@:generic`),
 * so `Int`, `Float`, `Bool` and struct values are stored unboxed on every target. Keys are compared by their text and
 * kept in the order they were added. `keys`, `iterator` and `keyValueIterator` give the keys as they were when called,
 * so a loop may change the map.
 */
@:generic
class StringMap<V> implements IMap<String, V> {
	var entries:HashMap<String, V>;

	/** An empty map. */
	public function new()
		entries = new HashMap<String, V>();

	/** Maps `key` to `value`, replacing what it mapped to. */
	public inline function set(key:String, value:V):Void
		entries.set(key, value);

	/** What `key` maps to, or null when it maps to nothing. */
	public inline function get(key:String):Null<V>
		return entries.get(key);

	/** Whether `key` maps to a value. */
	public inline function exists(key:String):Bool
		return entries.exists(key);

	/** Removes `key`. Returns whether it mapped to a value. */
	public inline function remove(key:String):Bool
		return entries.remove(key);

	/** The keys, in the order they were added, as they were when it was called. */
	public function keys():Iterator<String>
		return entries.keys().iterator();

	/** The values, in the order of `keys`, as they were when it was called. */
	public function iterator():Iterator<V>
		return entries.values().iterator();

	/** Each key with its value, for `for (key => value in map)`: the keys when it was called, each value when reached. */
	public function keyValueIterator():KeyValueIterator<String, V>
		return new MapKeyValueIterator(this);

	/** A new map with the same keys and values. */
	public function copy():StringMap<V> {
		var result = new StringMap<V>();
		result.entries = entries.copy();
		return result;
	}

	/** The map as `[key => value, ...]`. */
	public function toString():String
		return entries.toString();

	/** Removes every key. */
	public inline function clear():Void
		entries.clear();

	/** How many keys the map has. */
	public inline function size():Int
		return entries.size();
}

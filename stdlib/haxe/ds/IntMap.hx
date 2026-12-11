package haxe.ds;

import haxe.Constraints.IMap;
import haxe.iterators.MapKeyValueIterator;
import std.collections.HashMap;

/**
 * Haxe's map of `Int` keys, written in Haxe over `HashMap`: each `IntMap<V>` is a class of its own (`@:generic`),
 * so `Int`, `Float`, `Bool` and struct values are stored unboxed on every target. Keys are compared by value and
 * kept in the order they were added. `keys`, `iterator` and `keyValueIterator` give the keys as they were when called,
 * so a loop may change the map.
 */
@:generic
class IntMap<V> implements IMap<Int, V> {
	var entries:HashMap<Int, V>;

	/** An empty map. */
	public function new()
		entries = new HashMap<Int, V>();

	/** Maps `key` to `value`, replacing what it mapped to. */
	public inline function set(key:Int, value:V):Void
		entries.set(key, value);

	/** What `key` maps to, or null when it maps to nothing. */
	public inline function get(key:Int):Null<V>
		return entries.get(key);

	/** Whether `key` maps to a value. */
	public inline function exists(key:Int):Bool
		return entries.exists(key);

	/** Removes `key`. Returns whether it mapped to a value. */
	public inline function remove(key:Int):Bool
		return entries.remove(key);

	/** The keys, in the order they were added, as they were when it was called. */
	public function keys():Iterator<Int>
		return entries.keys().iterator();

	/** The values, in the order of `keys`, as they were when it was called. */
	public function iterator():Iterator<V>
		return entries.values().iterator();

	/** Each key with its value, for `for (key => value in map)`: the keys when it was called, each value when reached. */
	public function keyValueIterator():KeyValueIterator<Int, V>
		return new MapKeyValueIterator(this);

	/** A new map with the same keys and values. */
	public function copy():IntMap<V> {
		var result = new IntMap<V>();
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

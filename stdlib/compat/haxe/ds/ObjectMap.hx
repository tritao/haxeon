package haxe.ds;

import haxe.Constraints.IMap;
import std.collections.MapWalkRecord;

/**
 * Haxe's map of object keys, compared by identity: a thin forwarding shim over `runtime.ObjectMap<K, V>`.
 */
@:generic
class ObjectMap<K, V> implements IMap<K, V> {
	var entries:runtime.ObjectMap<K, V>;

	/** An empty map. */
	public function new()
		entries = new runtime.ObjectMap<K, V>();

	/** Maps `key` to `value`, replacing what it mapped to. */
	public inline function set(key:K, value:V):Void
		entries.set(key, value);

	/** What `key` maps to, or null when it maps to nothing. */
	public inline function get(key:K):Null<V>
		return entries.get(key);

	/** Whether `key` maps to a value. */
	public inline function exists(key:K):Bool
		return entries.exists(key);

	/** Removes `key`. Returns whether it mapped to a value. */
	public inline function remove(key:K):Bool
		return entries.remove(key);

	/** Removes every key. */
	public inline function clear():Void
		entries.clear();

	/** How many keys the map has. */
	@:noCompletion public inline function size():Int
		return entries.size();

	/** The keys, in a new array, in entry order. */
	@:noCompletion public inline function keyArray():Array<K>
		return entries.keyArray();

	/** The values, in a new array, in the order of `keyArray`. */
	@:noCompletion public inline function valueArray():Array<V>
		return entries.valueArray();

	/** The keys, as they were when it was called. */
	public inline function keys():Iterator<K>
		return entries.keys();

	/** The values, as they were when it was called. */
	public inline function iterator():Iterator<V>
		return entries.iterator();

	/** Each key with its value, for `for (key => value in map)`. */
	public inline function keyValueIterator():KeyValueIterator<K, V>
		return entries.keyValueIterator();

	/** The record a loop's walk over the entries starts from (`MapWalkRecord`). */
	@:noCompletion public inline function walkRecord():MapWalkRecord
		return entries.walkRecord();

	/** The end of the entries a loop's walk visits: keys added after it are not visited. */
	@:noCompletion public inline function walkEnd():Int
		return entries.walkEnd();

	/** The first live entry position from `from` up to `end`, -1 when none is left, -2 when moved. */
	@:noCompletion public inline function walkNext(record:MapWalkRecord, from:Int, end:Int):Int
		return entries.walkNext(record, from, end);

	/** The key at a position `walkNext` gave. */
	@:noCompletion public inline function walkKey(position:Int):K
		return entries.walkKey(position);

	/** The value at a position `walkNext` gave. */
	@:noCompletion public inline function walkValue(position:Int):V
		return entries.walkValue(position);

	/** The map as `[key => value, ...]`. */
	public inline function toString():String
		return entries.toString();

	/** A new map with the same keys and values. */
	public function copy():ObjectMap<K, V> {
		var result = new ObjectMap<K, V>();
		result.entries = entries.copy();
		return result;
	}
}

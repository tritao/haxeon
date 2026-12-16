package std.collections;

import std.Comparison;

/**
 * A map whose keys are kept in their order (`Comparable`): iteration, `keys` and `values` go from the least key to the
 * greatest, and `floor` and `ceiling` find the nearest keys to one that may be absent. The keys are held sorted in an array
 * and found by binary search: a lookup is O(log n), and adding or removing a key moves the keys after it.
 */
class SortedMap<K:Comparable, V> {
	final sortedKeys:Array<K> = [];
	final sortedValues:Array<V> = [];

	/** An empty map. */
	public function new() {}

	/** How many keys are held. */
	public function size():Int
		return sortedKeys.length;

	/** Whether no key is held. */
	public function isEmpty():Bool
		return sortedKeys.length == 0;

	/** Sets the value of `key`, adding the key in its place when it is new. */
	public function set(key:K, value:V):Void {
		var index = search(key);
		if (index >= 0)
			sortedValues[index] = value;
		else {
			var at = -index - 1;
			sortedKeys.insert(at, key);
			sortedValues.insert(at, value);
		}
	}

	/** The value of `key`, or null when it is absent. */
	public function get(key:K):Null<V> {
		var index = search(key);
		return index >= 0 ? sortedValues[index] : null;
	}

	/** Whether `key` is held. */
	public function exists(key:K):Bool
		return search(key) >= 0;

	/** Removes `key`: whether it was held. */
	public function remove(key:K):Bool {
		var index = search(key);
		if (index < 0)
			return false;
		var last = sortedKeys.length - 1;
		for (i in index...last) {
			sortedKeys[i] = sortedKeys[i + 1];
			sortedValues[i] = sortedValues[i + 1];
		}
		sortedKeys.truncate(last);
		sortedValues.truncate(last);
		return true;
	}

	/** Removes every key. */
	public function clear():Void {
		sortedKeys.truncate(0);
		sortedValues.truncate(0);
	}

	/** The least key, or null when empty. */
	public function first():Null<K>
		return sortedKeys.length == 0 ? null : sortedKeys[0];

	/** The greatest key, or null when empty. */
	public function last():Null<K>
		return sortedKeys.length == 0 ? null : sortedKeys[sortedKeys.length - 1];

	/** The greatest key at or below `key`, or null when there is none. */
	public function floor(key:K):Null<K> {
		var index = search(key);
		if (index >= 0)
			return sortedKeys[index];
		var before = -index - 2;
		return before >= 0 ? sortedKeys[before] : null;
	}

	/** The least key at or above `key`, or null when there is none. */
	public function ceiling(key:K):Null<K> {
		var index = search(key);
		if (index >= 0)
			return sortedKeys[index];
		var after = -index - 1;
		return after < sortedKeys.length ? sortedKeys[after] : null;
	}

	/** The keys from least to greatest, as a new array. */
	public function keys():Array<K>
		return sortedKeys.copy();

	/** The values in the order of their keys, as a new array. */
	public function values():Array<V>
		return sortedValues.copy();

	/** The keys from least to greatest, for `for (key in map)`, as they are when iteration starts. */
	public function iterator():Iterator<K>
		return sortedKeys.copy().iterator();

	/** The keys and values in key order, for `for (key => value in map)`, as they are when iteration starts. */
	public inline function keyValueIterator():SortedMapKeyValueIterator<K, V>
		return new SortedMapKeyValueIterator(sortedKeys.copy(), sortedValues.copy());

	/** Where `key` is (its index), or where it would go as `-(index + 1)` when it is absent. */
	function search(key:K):Int {
		var low = 0, high = sortedKeys.length - 1;
		while (low <= high) {
			var middle = (low + high) >>> 1, order = Comparison.compare(sortedKeys[middle], key);
			if (order < 0)
				low = middle + 1;
			else if (order > 0)
				high = middle - 1;
			else
				return middle;
		}
		return -(low + 1);
	}
}

/** What `map.keyValueIterator()` gives: the keys and values in key order, as they were when it was made. */
class SortedMapKeyValueIterator<K, V> {
	final keys:Array<K>;
	final values:Array<V>;
	var index:Int = 0;

	internal function new(keys:Array<K>, values:Array<V>) {
		this.keys = keys;
		this.values = values;
	}

	/** Whether `next()` has a value to give. */
	public inline function hasNext():Bool
		return index < keys.length;

	/** The next value; call it only after `hasNext()` answered true. */
	public inline function next():{key:K, value:V} {
		var at = index++;
		return {key: keys[at], value: values[at]};
	}
}

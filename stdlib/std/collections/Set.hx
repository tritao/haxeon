package std.collections;

/**
 * Values kept once each, compared by value through their `Hashable` conformance, as `HashMap`'s keys are: adding a value
 * equal to one held changes nothing. Iteration gives the values in the order they were added, except that removing one
 * moves the last added into its place.
 */
class Set<T:Hashable> {
	final entries = new HashMap<T, Bool>();

	/** An empty set. */
	public function new() {}

	/** A set of `values`, each kept once. */
	public static function of<T:Hashable>(values:Array<T>):Set<T> {
		var result = new Set<T>();
		for (value in values)
			result.entries.set(value, true);
		return result;
	}

	/** Adds `value`: whether it was not held before. */
	public function add(value:T):Bool {
		if (entries.exists(value))
			return false;
		entries.set(value, true);
		return true;
	}

	/** Whether `value`, or one equal to it, is held. */
	public function has(value:T):Bool
		return entries.exists(value);

	/** Removes `value`: whether it was held. */
	public function remove(value:T):Bool
		return entries.remove(value);

	/** How many values are held. */
	public function size():Int
		return entries.size();

	/** Whether no value is held. */
	public function isEmpty():Bool
		return entries.size() == 0;

	/** Removes every value. */
	public function clear():Void
		entries.clear();

	/** The values, as a new array. */
	public function values():Array<T>
		return entries.keys();

	/** A set of the same values, which changes apart from this one. */
	public function copy():Set<T> {
		var result = new Set<T>();
		for (value in entries.keys())
			result.entries.set(value, true);
		return result;
	}

	/** The values, for `for (value in set)`; changing the set while iterating does not change what is iterated. */
	public function iterator():Iterator<T>
		return entries.keys().iterator();
}

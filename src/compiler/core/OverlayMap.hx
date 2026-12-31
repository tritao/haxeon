package compiler.core;

/**
 * An immutable string-keyed map as a large `base` shared between snapshots and the small `delta` of what one changed over it, so
 * that a snapshot which changes a few entries of a program-wide table copies only those. `updated` makes the next snapshot and
 * leaves this one as it was; past `MAX_DELTA` entries it folds the delta into a fresh base, so a lookup never goes deeper than
 * the two. A null value in the delta stands for an entry the snapshot removed, so `V` itself is never null.
 *
 * `base` is written only while the program that made it is being built (`SemanticProgram.registerModule`), never to change an
 * entry.
 */
class OverlayMap<V> {
	public static inline final MAX_DELTA = 32;

	public final base:Map<String, V>;
	public final delta:Null<Map<String, Null<V>>>;

	final deltaSize:Int;
	var merged:Null<Map<String, V>> = null;

	public function new(base:Map<String, V>, ?delta:Map<String, Null<V>>, deltaSize = 0) {
		this.base = base;
		this.delta = delta;
		this.deltaSize = deltaSize;
	}

	public inline function get(key:String):Null<V> {
		var changed = delta;
		return changed != null && changed.exists(key) ? changed.get(key) : base.get(key);
	}

	public inline function exists(key:String):Bool {
		var changed = delta;
		return changed != null && changed.exists(key) ? changed.get(key) != null : base.exists(key);
	}

	/** This map with each key of `changes` set to its value, or removed where the value is null. */
	public function updated(changes:Map<String, Null<V>>):OverlayMap<V> {
		if (Maps.isEmpty(changes))
			return this;
		var previous = delta,
			next:Map<String, Null<V>> = previous == null ? [] : previous.copy(),
			size = deltaSize;
		for (key => value in changes) {
			if (!next.exists(key))
				size++;
			next.set(key, value);
		}
		if (size <= MAX_DELTA)
			return new OverlayMap(base, next, size);
		return new OverlayMap(merge(base, next));
	}

	/**
	 * Every entry as one map, for a walk or an analysis of the whole table; not to be written. It is `base` itself without a delta,
	 * and otherwise a copy, made once.
	 */
	public function flattened():Map<String, V> {
		var changed = delta;
		if (changed == null)
			return base;
		var made = merged;
		if (made == null) {
			made = merge(base, changed);
			merged = made;
		}
		return made;
	}

	public inline function iterator():Iterator<V>
		return flattened().iterator();

	public inline function keyValueIterator():KeyValueIterator<String, V>
		return flattened().keyValueIterator();

	static function merge<V>(base:Map<String, V>, delta:Map<String, Null<V>>):Map<String, V> {
		var result = base.copy();
		for (key => value in delta)
			if (value == null)
				result.remove(key);
			else
				result.set(key, value);
		return result;
	}
}

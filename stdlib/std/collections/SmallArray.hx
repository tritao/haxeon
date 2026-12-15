package std.collections;

/**
 * A sequence optimized for small element counts: up to `INLINE_CAPACITY` (4) elements are stored inline in fields
 * without allocating a backing `Array<T>`. Pushing past `INLINE_CAPACITY` spills the elements into a backing array and
 * clears the inline slots so no stale references are retained.
 *
 * When a `SmallArray` does not escape its enclosing function and stays within inline capacity, escape analysis and
 * scalar replacement (`IrEscapeSroa`) can eliminate the `SmallArray` allocation altogether.
 */
final class SmallArray<T> {
	/** Maximum number of elements stored inline before spilling to a backing `Array<T>`. */
	public static inline final INLINE_CAPACITY = 4;

	var s0:Null<T> = null;
	var s1:Null<T> = null;
	var s2:Null<T> = null;
	var s3:Null<T> = null;
	var overflow:Null<Array<T>> = null;
	var count:Int = 0;

	/** An empty small array. */
	public inline function new() {}

	/** A small array containing the elements of `values` in order. */
	public static function of<T>(values:Array<T>):SmallArray<T> {
		var result = new SmallArray<T>();
		for (value in values)
			result.push(value);
		return result;
	}

	/** How many values are held. */
	public var length(get, never):Int;

	inline function get_length():Int
		return count;

	/** Whether no value is held. */
	public inline function isEmpty():Bool
		return count == 0;

	/** Whether storage has spilled from inline slots into a heap `Array<T>`. */
	public inline function isSpilled():Bool
		return overflow != null;

	/** Appends `value` and returns the new length. */
	public inline function push(value:T):Int {
		var spilled = overflow;
		if (spilled != null) {
			spilled.push(value);
			count = spilled.length;
			return count;
		}
		var n = count;
		if (n < INLINE_CAPACITY) {
			switch (n) {
				case 0:
					s0 = value;
				case 1:
					s1 = value;
				case 2:
					s2 = value;
				default:
					s3 = value;
			}
			count = n + 1;
			return count;
		}
		overflow = makeSpillArray((cast s0:T), (cast s1:T), (cast s2:T), (cast s3:T), value);
		s0 = null;
		s1 = null;
		s2 = null;
		s3 = null;
		count = 5;
		return 5;
	}

	/** Removes and returns the last value, or `null` when empty. */
	public inline function pop():Null<T> {
		if (count == 0)
			return null;
		var spilled = overflow;
		if (spilled != null) {
			var value = spilled.pop();
			count = spilled.length;
			return value;
		}
		var next = count - 1;
		count = next;
		return switch (next) {
			case 0:
				var value = s0;
				s0 = null;
				value;
			case 1:
				var value = s1;
				s1 = null;
				value;
			case 2:
				var value = s2;
				s2 = null;
				value;
			default:
				var value = s3;
				s3 = null;
				value;
		};
	}

	/** Returns the value at `index`; throws `Exception` if out of bounds. */
	public inline function get(index:Int):T {
		if (index < 0 || index >= count)
			throwOutOfBounds(index, count);
		var spilled = overflow;
		if (spilled != null)
			return spilled[index];
		return switch (index) {
			case 0: cast s0;
			case 1: cast s1;
			case 2: cast s2;
			default: cast s3;
		};
	}

	/** Replaces the value at `index` with `value` and returns `value`; throws `Exception` if out of bounds. */
	public inline function set(index:Int, value:T):T {
		if (index < 0 || index >= count)
			throwOutOfBounds(index, count);
		var spilled = overflow;
		if (spilled != null)
			return spilled[index] = value;
		switch (index) {
			case 0:
				s0 = value;
			case 1:
				s1 = value;
			case 2:
				s2 = value;
			default:
				s3 = value;
		}
		return value;
	}

	/** The first value, or `null` when empty. */
	public inline function first():Null<T> {
		if (count == 0)
			return null;
		var spilled = overflow;
		return spilled != null ? spilled[0] : s0;
	}

	/** The last value, or `null` when empty. */
	public inline function last():Null<T> {
		if (count == 0)
			return null;
		var spilled = overflow;
		if (spilled != null)
			return spilled[count - 1];
		return switch (count - 1) {
			case 0: s0;
			case 1: s1;
			case 2: s2;
			default: s3;
		};
	}

	/** Removes every value and releases any spilled backing array so no references are retained. */
	public function clear():Void {
		s0 = null;
		s1 = null;
		s2 = null;
		s3 = null;
		var spilled = overflow;
		if (spilled != null) {
			spilled.truncate(0);
			overflow = null;
		}
		count = 0;
	}

	/** Returns a fresh `Array<T>` containing the elements in order. */
	public function toArray():Array<T> {
		var spilled = overflow;
		if (spilled != null)
			return spilled.copy();
		return switch (count) {
			case 0: [];
			case 1: [cast s0];
			case 2: [cast s0, cast s1];
			case 3: [cast s0, cast s1, cast s2];
			default: [cast s0, cast s1, cast s2, cast s3];
		};
	}

	/** Returns a shallow copy with independent storage. */
	public function copy():SmallArray<T> {
		var result = new SmallArray<T>();
		var spilled = overflow;
		if (spilled != null) {
			if (count <= INLINE_CAPACITY) {
				for (index in 0...count)
					result.push(spilled[index]);
			} else {
				result.overflow = spilled.copy();
				result.count = count;
			}
			return result;
		}
		result.s0 = s0;
		result.s1 = s1;
		result.s2 = s2;
		result.s3 = s3;
		result.count = count;
		return result;
	}

	/** Iterates over the elements in order without allocating a snapshot array. */
	public inline function iterator():SmallArrayIterator<T>
		return new SmallArrayIterator<T>(this);

	static function makeSpillArray<T>(a:T, b:T, c:T, d:T, e:T):Array<T>
		return [a, b, c, d, e];

	static function throwOutOfBounds(index:Int, count:Int):Void {
		throw new Exception('index $index is outside the small array\'s $count values');
	}
}

/** Forward iterator over a `SmallArray<T>`, returned by `SmallArray.iterator()`. */
final class SmallArrayIterator<T> {
	final source:SmallArray<T>;
	var index:Int;

	/** Creates an iterator positioned at the start of `source`. */
	public inline function new(source:SmallArray<T>) {
		this.source = source;
		this.index = 0;
	}

	/** Whether another element is available. */
	public inline function hasNext():Bool
		return index < source.length;

	/** Returns the next element and advances the iterator. */
	public inline function next():T
		return source.get(index++);
}

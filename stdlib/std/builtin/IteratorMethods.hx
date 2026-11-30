package std.builtin;

/**
	Iterator methods written in Haxe instead of built into the compiler. A call `values.name(arguments)` on an iterator that the
	compiler does not implement natively (`hasNext` and `next` it does) is typed as `IteratorMethods.name(values, arguments)`.
	`map` and `filter` are lazy: they answer an iterator that runs `values` as it is run. The others run `values`, to its end or
	until they know, so the iterator is spent after them.
**/
class IteratorMethods {
	/** `values.map(transform)`: an iterator of what `transform` gives for each value, made as it is read. */
	public static function map<T, S>(values:Iterator<T>, transform:T->S):Iterator<S>
		return {hasNext: () -> values.hasNext(), next: () -> transform(values.next())};

	/** `values.filter(test)`: an iterator of the values `test` accepts, found as it is read. */
	public static function filter<T>(values:Iterator<T>, test:T->Bool):Iterator<T> {
		var ready = false, pending:Null<T> = null;
		function advance():Bool {
			while (!ready && values.hasNext()) {
				var value = values.next();
				if (test(value)) {
					pending = value;
					ready = true;
				}
			}
			return ready;
		}
		return {hasNext: advance,
			next: () -> {
				if (!advance())
					throw new Exception("Iterator.next: no value is left");
				ready = false;
				var value:T = cast pending;
				pending = null;
				value;
			}
		};
	}

	/** `values.fold(initial, combine)`: `combine` applied to each value and the result so far, from `initial`. */
	public static function fold<T, R>(values:Iterator<T>, initial:R, combine:(R, T) -> R):R {
		var result = initial;
		for (value in values)
			result = combine(result, value);
		return result;
	}

	/** `values.any(test)`: whether `test` accepts some value; it stops at the first. */
	public static function any<T>(values:Iterator<T>, test:T->Bool):Bool {
		for (value in values)
			if (test(value))
				return true;
		return false;
	}

	/** `values.all(test)`: whether `test` accepts every value, true for none; it stops at the first it rejects. */
	public static function all<T>(values:Iterator<T>, test:T->Bool):Bool {
		for (value in values)
			if (!test(value))
				return false;
		return true;
	}

	/** `values.count(test)`: how many values `test` accepts. */
	public static function count<T>(values:Iterator<T>, test:T->Bool):Int {
		var result = 0;
		for (value in values)
			if (test(value))
				result++;
		return result;
	}

	/** `values.find(test)`: the first value `test` accepts, or null; it stops there. */
	public static function find<T>(values:Iterator<T>, test:T->Bool):Null<T> {
		for (value in values)
			if (test(value))
				return value;
		return null;
	}

	/** `values.toArray()`: the values left, in order, as a new array. */
	public static function toArray<T>(values:Iterator<T>):Array<T>
		return [for (value in values) value];
}

package std.builtin;

/**
	Iterator methods written in Haxe instead of built into the compiler. A call `values.name(arguments)` on an iterator that the
	compiler does not implement natively (`hasNext` and `next` it does) is typed as `IteratorMethods.name(values, arguments)`.
	`map` and `filter` are lazy: they answer an iterator that runs `values` as it is run. The others run `values`, to its end or
	until they know, so the iterator is spent after them.
 **/
class IteratorMethods {
	/** `values.map(transform)`: an iterator of what `transform` gives for each value, made as it is read. */
	public static inline function map<T, S>(values:Iterator<T>, escaping transform:T->S):MapIterator<T, S>
		return MapIterator(values, transform);

	/** `values.filter(test)`: an iterator of the values `test` accepts, found as it is read. */
	public static inline function filter<T>(values:Iterator<T>, escaping test:T->Bool):FilterIterator<T>
		return FilterIterator(values, test);

	/** `values.take(count)`: an iterator of at most the first `count` values. */
	public static inline function take<T>(values:Iterator<T>, count:Int):TakeIterator<T>
		return TakeIterator(values, count);

	/** `values.skip(count)`: an iterator of the values after skipping the first `count`. */
	public static inline function skip<T>(values:Iterator<T>, count:Int):SkipIterator<T>
		return SkipIterator(values, count);

	/** `values.takeWhile(test)`: an iterator of the leading values `test` accepts, stopping at the first it rejects. */
	public static inline function takeWhile<T>(values:Iterator<T>, escaping test:T->Bool):TakeWhileIterator<T>
		return TakeWhileIterator(values, test);

	/** `values.skipWhile(test)`: an iterator that skips leading values `test` accepts, then yields the rest. */
	public static inline function skipWhile<T>(values:Iterator<T>, escaping test:T->Bool):SkipWhileIterator<T>
		return SkipWhileIterator(values, test);

	/** `values.fold(initial, combine)`: `combine` applied to each value and the result so far, from `initial`. */
	public static function fold<T, R>(values:Iterator<T>, initial:R, combine:(R, T) -> R):R {
		var result = initial;
		for (value in values)
			result = combine(result, value);
		return result;
	}

	/** `values.sum()`: the sum of the numeric values, or zero when none remain. */
	public static function sum<T:Numeric>(values:Iterator<T>):T {
		var total:T = 0;
		for (value in values)
			total = total + value;
		return total;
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

	/** `values.count(test)`: how many values `test` accepts, or how many values remain when `test` is omitted. */
	public static function count<T>(values:Iterator<T>, ?test:T->Bool):Int {
		var result = 0;
		if (test == null) {
			for (_ in values)
				result++;
		} else {
			final predicate = test;
			for (value in values)
				if (predicate(value))
					result++;
		}
		return result;
	}

	/** `values.find(test)`: the first value `test` accepts, or null; it stops there. */
	public static function find<T>(values:Iterator<T>, test:T->Bool):Null<T> {
		for (value in values)
			if (test(value))
				return value;
		return null;
	}

	/** `values.forEach(action)`: runs `action` on each remaining value in order. */
	public static function forEach<T>(values:Iterator<T>, action:T->Void):Void {
		for (value in values)
			action(value);
	}

	/** `values.toArray()`: the values left, in order, as a new array. */
	public static function toArray<T>(values:Iterator<T>):Array<T>
		return [for (value in values) value];
}

/** What `values.map(transform)` gives: each value of `values` through `transform`, as it is read. */
class MapIterator<T, S> {
	final transform:T->S;

	internal function new(final values:Iterator<T>, escaping transform:T->S) {
		this.transform = transform;
	}

	/** Whether `next()` has a value to give. */
	public inline function hasNext():Bool
		return values.hasNext();

	/** The next value; call it only after `hasNext()` answered true. */
	public inline function next():S
		return transform(values.next());
}

/** What `values.filter(test)` gives: the values of `values` that `test` accepts, found as it is read. */
class FilterIterator<T> {
	final test:T->Bool;
	var ready:Bool = false;
	var pending:Null<T> = null;

	internal function new(final values:Iterator<T>, escaping test:T->Bool) {
		this.test = test;
	}

	/** Whether `next()` has a value to give. */
	public function hasNext():Bool {
		while (!ready && values.hasNext()) {
			var value = values.next();
			if (test(value)) {
				pending = value;
				ready = true;
			}
		}
		return ready;
	}

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():T {
		if (!hasNext())
			throw Exception("the iterator has no value left");
		ready = false;
		var value:T = cast pending;
		pending = null;
		return value;
	}
}

/** What `values.take(count)` gives: at most the first `count` values of `values`. */
class TakeIterator<T> {
	final values:Iterator<T>;
	var remaining:Int;

	internal function new(values:Iterator<T>, count:Int) {
		this.values = values;
		this.remaining = count;
	}

	/** Whether `next()` has a value to give. */
	public inline function hasNext():Bool
		return remaining > 0 && values.hasNext();

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():T {
		if (!hasNext())
			throw Exception("the iterator has no value left");
		remaining--;
		return values.next();
	}
}

/** What `values.skip(count)` gives: the values of `values` after discarding the first `count`. */
class SkipIterator<T> {
	final values:Iterator<T>;
	var remaining:Int;

	internal function new(values:Iterator<T>, count:Int) {
		this.values = values;
		this.remaining = count;
	}

	/** Whether `next()` has a value to give. */
	public function hasNext():Bool {
		while (remaining > 0 && values.hasNext()) {
			values.next();
			remaining--;
		}
		return values.hasNext();
	}

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():T {
		if (!hasNext())
			throw Exception("the iterator has no value left");
		return values.next();
	}
}

/** What `values.takeWhile(test)` gives: leading values of `values` that `test` accepts. */
class TakeWhileIterator<T> {
	final values:Iterator<T>;
	final test:T->Bool;
	var done:Bool = false;
	var ready:Bool = false;
	var pending:Null<T> = null;

	internal function new(values:Iterator<T>, escaping test:T->Bool) {
		this.values = values;
		this.test = test;
	}

	/** Whether `next()` has a value to give. */
	public function hasNext():Bool {
		if (done)
			return false;
		if (!ready) {
			if (!values.hasNext()) {
				done = true;
				return false;
			}
			var value = values.next();
			if (test(value)) {
				pending = value;
				ready = true;
			} else {
				done = true;
				return false;
			}
		}
		return ready;
	}

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():T {
		if (!hasNext())
			throw Exception("the iterator has no value left");
		ready = false;
		var value:T = cast pending;
		pending = null;
		return value;
	}
}

/** What `values.skipWhile(test)` gives: values of `values` starting from the first that `test` rejects. */
class SkipWhileIterator<T> {
	final values:Iterator<T>;
	final test:T->Bool;
	var skipping:Bool = true;
	var ready:Bool = false;
	var pending:Null<T> = null;

	internal function new(values:Iterator<T>, escaping test:T->Bool) {
		this.values = values;
		this.test = test;
	}

	/** Whether `next()` has a value to give. */
	public function hasNext():Bool {
		if (ready)
			return true;
		if (!skipping)
			return values.hasNext();
		while (values.hasNext()) {
			var value = values.next();
			if (!test(value)) {
				skipping = false;
				pending = value;
				ready = true;
				return true;
			}
		}
		skipping = false;
		return false;
	}

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():T {
		if (!hasNext())
			throw Exception("the iterator has no value left");
		if (ready) {
			ready = false;
			var value:T = cast pending;
			pending = null;
			return value;
		}
		return values.next();
	}
}

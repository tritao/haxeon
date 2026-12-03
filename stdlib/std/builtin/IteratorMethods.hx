package std.builtin;

/**
	Iterator methods written in Haxe instead of built into the compiler. A call `values.name(arguments)` on an iterator that the
	compiler does not implement natively (`hasNext` and `next` it does) is typed as `IteratorMethods.name(values, arguments)`.
	`map` and `filter` are lazy: they answer an iterator that runs `values` as it is run. The others run `values`, to its end or
	until they know, so the iterator is spent after them.
**/
class IteratorMethods {
	/** `values.map(transform)`: an iterator of what `transform` gives for each value, made as it is read. */
	public static inline function map<T, S>(values:Iterator<T>, @:escaping transform:T->S):MapIterator<T, S>
		return new MapIterator(values, transform);

	/** `values.filter(test)`: an iterator of the values `test` accepts, found as it is read. */
	public static inline function filter<T>(values:Iterator<T>, @:escaping test:T->Bool):FilterIterator<T>
		return new FilterIterator(values, test);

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

/** What `values.map(transform)` gives: each value of `values` through `transform`, as it is read. */
class MapIterator<T, S> {
	final values:Iterator<T>;
	final transform:T->S;

	internal function new(values:Iterator<T>, @:escaping transform:T->S) {
		this.values = values;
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
	final values:Iterator<T>;
	final test:T->Bool;
	var ready:Bool = false;
	var pending:Null<T> = null;

	internal function new(values:Iterator<T>, @:escaping test:T->Bool) {
		this.values = values;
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
			throw new Exception("Iterator.next: no value is left");
		ready = false;
		var value:T = cast pending;
		pending = null;
		return value;
	}
}

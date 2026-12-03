package std.builtin;

/**
	Array methods written in Haxe instead of built into the compiler. A call
	`values.name(arguments)` that the compiler does not implement natively is
	typed as `ArrayMethods.name(values, arguments)`, so adding an array method
	means adding a generic function here.
**/
class ArrayMethods {
	/** `values.filter(predicate)`: a new array of the values `predicate` accepts, in order. */
	public static function filter<T>(values:Array<T>, predicate:T->Bool):Array<T> {
		var result:Array<T> = [];
		for (value in values)
			if (predicate(value))
				result.push(value);
		return result;
	}

	/** `values.map(transform)`: a new array of what `transform` gives for each value, in order. */
	public static function map<T, S>(values:Array<T>, transform:T->S):Array<S> {
		var result:Array<S> = [];
		for (value in values)
			result.push(transform(value));
		return result;
	}

	/**
		The last index at which `value` is found, searching back from `fromIndex` (the end by default; a negative one counts
		from the end), or -1. Elements compare as `==` does for their type.
	**/
	public static function lastIndexOf<T>(values:Array<T>, value:T, ?fromIndex:Int):Int {
		var index = fromIndex == null ? values.length - 1 : fromIndex;
		if (index >= values.length)
			index = values.length - 1;
		else if (index < 0)
			index = values.length + index;
		while (index >= 0) {
			if (values[index] == value)
				return index;
			index--;
		}
		return -1;
	}

	/** Each index with the element there when `next()` reaches it, as Haxe's `ArrayKeyValueIterator`. */
	public static inline function keyValueIterator<T>(values:Array<T>):ArrayKeyValueIterator<T>
		return new ArrayKeyValueIterator(values);

	/** Joins elements that are not Strings (which the runtime joins directly) as interpolation writes them. */
	public static function join<T>(values:Array<T>, separator:String):String {
		var parts:Array<String> = [];
		for (value in values)
			parts.push('$value');
		return parts.join(separator);
	}

	/** `values.fold(initial, combine)`: `combine` applied to each element and the result so far, from `initial`, in order. */
	public static function fold<T, R>(values:Array<T>, initial:R, combine:(R, T) -> R):R {
		var result = initial;
		for (value in values)
			result = combine(result, value);
		return result;
	}

	/** `values.any(test)`: whether `test` accepts some element; it stops at the first. */
	public static function any<T>(values:Array<T>, test:T->Bool):Bool {
		for (value in values)
			if (test(value))
				return true;
		return false;
	}

	/** `values.all(test)`: whether `test` accepts every element, true for an empty array; it stops at the first it rejects. */
	public static function all<T>(values:Array<T>, test:T->Bool):Bool {
		for (value in values)
			if (!test(value))
				return false;
		return true;
	}

	/** `values.count(test)`: how many elements `test` accepts. */
	public static function count<T>(values:Array<T>, test:T->Bool):Int {
		var result = 0;
		for (value in values)
			if (test(value))
				result++;
		return result;
	}

	/** `values.find(test)`: the first element `test` accepts, or null. */
	public static function find<T>(values:Array<T>, test:T->Bool):Null<T> {
		for (value in values)
			if (test(value))
				return value;
		return null;
	}

	/** `values.findIndex(test)`: the index of the first element `test` accepts, or -1. */
	public static function findIndex<T>(values:Array<T>, test:T->Bool):Int {
		for (index in 0...values.length)
			if (test(values[index]))
				return index;
		return -1;
	}

	/** `values.flatMap(transform)`: the arrays `transform` gives for each element, joined in order into a new array. */
	public static function flatMap<T, S>(values:Array<T>, transform:T->Array<S>):Array<S> {
		var result:Array<S> = [];
		for (value in values)
			for (item in transform(value))
				result.push(item);
		return result;
	}
}

/** What `values.keyValueIterator()` gives: each index with the element there when `next()` reaches it. */
class ArrayKeyValueIterator<T> {
	final values:Array<T>;
	var current:Int = 0;

	internal function new(values:Array<T>)
		this.values = values;

	/** Whether `next()` has a value to give. */
	public inline function hasNext():Bool
		return current < values.length;

	/** The next value; call it only after `hasNext()` answered true. */
	public inline function next():{key:Int, value:T} {
		var key = current++;
		return {key: key, value: values[key]};
	}
}

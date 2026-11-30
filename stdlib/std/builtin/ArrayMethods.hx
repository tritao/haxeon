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
	public static function keyValueIterator<T>(values:Array<T>):KeyValueIterator<Int, T> {
		var current = 0;
		return {hasNext: () -> current < values.length, next: () -> {key: current, value: values[current++]}};
	}

	/** Joins elements that are not Strings (which the runtime joins directly) through `Std.string`. */
	public static function join<T>(values:Array<T>, separator:String):String {
		var parts:Array<String> = [];
		for (value in values)
			parts.push(Std.string(value));
		return parts.join(separator);
	}
}

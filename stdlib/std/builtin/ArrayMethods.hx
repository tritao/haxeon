package std.builtin;

/**
	The methods of `Array`, each taking the array first: `values.name(arguments)` is typed as a call of
	`ArrayMethods.name(values, arguments)`, and `values.name` read as a value is that function bound to `values`
	(ADR 0020). An `extern` one is implemented by the compiler; the others are written here.
 **/
class ArrayMethods {
	/**
		Hints at space for `capacity` elements in total. Length and elements stay unchanged, even for
		types without a default. Smaller or negative hints do nothing. Wasm currently ignores the hint.
	 **/
	public static inline function reserve<T>(values:Array<T>, capacity:Int):Void {
		#if !wasm
		reserveStorage(cast values, capacity);
		#end
	}

	/** `values.push(value)`: adds `value` at the end and gives the new length. */
	public static extern function push<T>(values:Array<T>, value:T):Int;

	/** `values.add(value)`: `push`. */
	public static extern function add<T>(values:Array<T>, value:T):Int;

	/** `values.unshift(value)`: adds `value` at the start and gives the new length. */
	public static extern function unshift<T>(values:Array<T>, value:T):Int;

	/** `values.pop()`: removes the last element and gives it, or null when the array is empty. */
	public static extern function pop<T>(values:Array<T>):Null<T>;

	/** `values.shift()`: removes the first element and gives it, or null when the array is empty. */
	public static extern function shift<T>(values:Array<T>):Null<T>;

	/** `values.insert(pos, value)`: inserts `value` before index `pos`; a negative one counts from the end. */
	public static extern function insert<T>(values:Array<T>, pos:Int, value:T):Void;

	/** `values.remove(value)`: removes the first element equal to `value`, and gives whether there was one. */
	public static extern function remove<T>(values:Array<T>, value:T):Bool;

	/** `values.contains(value)`: whether an element equals `value`. */
	public static extern function contains<T>(values:Array<T>, value:T):Bool;

	/** `values.indexOf(value)`: the first index of an element equal to `value`, or -1. */
	public static extern function indexOf<T>(values:Array<T>, value:T):Int;

	/** `values.exists(predicate)`: whether `predicate` accepts an element, trying them in order until one is. */
	public static extern function exists<T>(values:Array<T>, predicate:T->Bool):Bool;

	/**
		`values.resize(length)`: shortens the array to `length` elements, or lengthens it with the element type's natural
		default (0, false, or null for a nullable type); on any other element type the call is a compile error (ADR 0030).
		`values.resize(length, fill)` lengthens it with copies of `fill` instead, as assigning `fill` to each new element
		would make them, and works for any element type.
	 **/
	@:overload(function(values:Array<T>, length:Int, fill:T) {})
	public static extern function resize<T>(values:Array<T>, length:Int):Void;

	/** `values.truncate(length)`: keeps the first `length` elements; an array no longer than that is left as it is. */
	public static extern function truncate<T>(values:Array<T>, length:Int):Void;

	/** `values.reverse()`: reverses the elements in place. */
	public static extern function reverse<T>(values:Array<T>):Void;

	/** `values.copy()`: a new array of the same elements. */
	public static extern function copy<T>(values:Array<T>):Array<T>;

	/** `values.concat(other)`: a new array of the elements of `values`, then those of `other`. */
	public static extern function concat<T>(values:Array<T>, other:Array<T>):Array<T>;

	/** `values.slice(pos, end)`: a new array of the elements from `pos` to before `end`, the end by default. */
	public static extern function slice<T>(values:Array<T>, pos:Int, ?end:Int):Array<T>;

	/** `values.splice(pos, len)`: removes `len` elements from `pos` and gives them, as a new array. */
	public static extern function splice<T>(values:Array<T>, pos:Int, len:Int):Array<T>;

	/** `values.sort(compare)`: sorts in place, `compare(a, b)` negative when `a` goes first. */
	public static extern function sort<T>(values:Array<T>, compare:T->T->Int):Void;

	/** `values.iterator()`: the elements, in order. */
	public static extern function iterator<T>(values:Array<T>):Iterator<T>;

	/** `values.filter(predicate)`: a new array of the values `predicate` accepts, in order. */
	public static function filter<T>(values:Array<T>, predicate:T->Bool):Array<T> {
		var result:Array<T> = [];
		for (value in values)
			if (predicate(value))
				result.push(value);
		return result;
	}

	/** `values.map(transform)`: a new array of what `transform` gives for each value, in order. */
	public static function map<T, S>(values:Array<T>, transform:T->S):Array<S>
		return [for (value in values) transform(value)];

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
		return ArrayKeyValueIterator(values);

	/** Joins elements that are not Strings (which the runtime joins directly) as interpolation writes them. */
	public static function join<T>(values:Array<T>, separator:String):String
		return [for (value in values) '$value'].join(separator);

	/** `values.fold(initial, combine)`: `combine` applied to each element and the result so far, from `initial`, in order. */
	public static function fold<T, R>(values:Array<T>, initial:R, combine:(R, T) -> R):R {
		var result = initial;
		for (value in values)
			result = combine(result, value);
		return result;
	}

	/** `values.sum()`: the sum of the numeric elements, or zero when the array is empty. */
	public static function sum<T:Numeric>(values:Array<T>):T {
		var total:T = 0;
		for (value in values)
			total = total + value;
		return total;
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

	/** `values.count(test)`: how many elements `test` accepts, or the array's length when `test` is omitted. */
	public static function count<T>(values:Array<T>, ?test:T->Bool):Int {
		if (test == null)
			return values.length;
		final predicate = test;
		var result = 0;
		for (value in values)
			if (predicate(value))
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

#if !wasm
@:hlNative("haxeon_runtime", "__array_reserve")
internal extern function reserveStorage(values:Array<Dynamic>, capacity:Int):Void;
#end

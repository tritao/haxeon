package std.collections;

/**
 * An array seen only to read: no member writes an element or changes the length, and it does not convert back to an
 * `Array<T>`. An `Array<T>` converts to it implicitly and without a copy, so a holder can hand out its own array instead of
 * a defensive `copy()`. It is a view and not a snapshot: whoever holds the array still changes what the view reads. Use
 * `copy()` for an array of one's own.
 *
 * It is the array itself at runtime, so making one allocates nothing, and a `for` loop over it is the loop over the array.
 */
@:forward(length, iterator, keyValueIterator, lastIndexOf, contains, copy, slice, map, filter, flatMap, fold,
	any, exists,
	all, count, find, findIndex, join)
abstract ReadonlyArray<T>(Array<T>) from Array<T> {
	/** `array` as a read-only view, without a copy: the implicit conversion, by name. */
	public static inline function fromArray<T>(array:Array<T>):ReadonlyArray<T>
		return array;

	/** The element at `index`; an index outside the array throws, as an array's does. */
	@:arrayAccess public inline function get(index:Int):T
		return this[index];

	/** Whether there are no elements. */
	public inline function isEmpty():Bool
		return this.length == 0;

	/**
	 * The first index of an element equal to `value`, from `fromIndex` on (the start by default; a negative one counts from the
	 * end), or -1.
	 */
	public inline function indexOf(value:T, ?fromIndex:Int):Int
		return fromIndex == null ? this.indexOf(value) : asSpan().indexOf(value, fromIndex);

	/** A new array of these elements, then those of `other`. */
	public inline function concat(other:ReadonlyArray<T>):Array<T>
		return this.concat(other.storage());

	/** Every element as a `ReadonlySpan`, without a copy. */
	public inline function asSpan():ReadonlySpan<T>
		return ReadonlySpan.of(this);

	/** The `length` elements from `offset` as a `ReadonlySpan`, without a copy; a range outside the array throws. */
	public inline function subspan(offset:Int, length:Int):ReadonlySpan<T>
		return ReadonlySpan.of(this, offset, length);

	/** The elements as an array prints: `[a,b]`. */
	public function toString():String
		return runtime.ValueText.of(this);

	/** The array itself, for this module's own reads. */
	inline function storage():Array<T>
		return this;
}

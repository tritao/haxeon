package std.collections;

import std.collections.Span.SpanIterator;
import std.collections.Span.SpanView;
import std.collections.Span.allIn;
import std.collections.Span.countIn;
import std.collections.Span.filterIn;
import std.collections.Span.findIn;
import std.collections.Span.findIndexIn;
import std.collections.Span.firstIndexIn;
import std.collections.Span.foldIn;
import std.collections.Span.lastIndexIn;
import std.collections.Span.mapIn;
import std.collections.Span.outsideSpan;
import std.collections.Span.sliceOf;
import std.collections.Span.viewOf;

/**
 * `length` consecutive elements of an `Array<T>`, seen only to read. It is a `Span` without its writes, and as cheap: a
 * value of three words that allocates nothing to make, slice or pass. It is a view and not a snapshot, so a write to the
 * array, or through a `Span` of it, shows here. `toArray()` copies. It is a borrowed view, as `Span` is, and cannot be stored.
 */
@:borrowedView
abstract ReadonlySpan<T>(SpanView<T>) {
	/** The number of elements. */
	public var length(get, never):Int;

	internal inline function new(view:SpanView<T>)
		this = view;

	/**
	 * The `length` elements of `array` from `offset`: from the start by default, and to the array's end. A range outside the
	 * array throws.
	 */
	public static inline function of<T>(array:Array<T>, offset:Int = 0, ?length:Int):ReadonlySpan<T>
		return ReadonlySpan<T>(viewOf(array, offset, length));

	/** The elements of `span`, seen only to read: the implicit conversion, by name. */
	public static inline function fromSpan<T>(span:Span<T>):ReadonlySpan<T>
		return span.asReadonly();

	/** A span of no elements. */
	public static inline function empty():ReadonlySpan<T> {
		final none:ReadonlyArray<T> = [];
		return none.asSpan();
	}

	inline function get_length():Int
		return this.length;

	/** Whether there are no elements. */
	public inline function isEmpty():Bool
		return this.length == 0;

	/** The element at `index`. */
	@:arrayAccess public inline function get(index:Int):T {
		if (index < 0 || index >= this.length)
			outsideSpan(index, this.length);
		return this.array[this.offset + index];
	}

	/** The `length` elements from `start`, to the end by default, as a span of the same array. A range outside this one throws. */
	public inline function slice(start:Int, ?length:Int):ReadonlySpan<T>
		return ReadonlySpan<T>(sliceOf(this, start, length));

	/** A new array of the elements. */
	public inline function toArray():Array<T>
		return this.array.slice(this.offset, this.offset + this.length);

	/** Whether an element equals `value`. */
	public inline function contains(value:T):Bool
		return firstIndexIn(this, value, 0) >= 0;

	/**
	 * The first index of an element equal to `value`, from `fromIndex` on (the start by default; a negative one counts from the
	 * end), or -1.
	 */
	public inline function indexOf(value:T, ?fromIndex:Int):Int
		return firstIndexIn(this, value, fromIndex ?? 0);

	/**
	 * The last index of an element equal to `value`, searching back from `fromIndex` (the end by default; a negative one counts
	 * from the end), or -1.
	 */
	public inline function lastIndexOf(value:T, ?fromIndex:Int):Int
		return lastIndexIn(this, value, fromIndex ?? this.length - 1);

	/** Whether `test` accepts some element; it stops at the first. */
	public inline function any(test:T->Bool):Bool
		return findIndexIn(this, test) >= 0;

	/** `any`, by the name `Array` also has for it. */
	public inline function exists(test:T->Bool):Bool
		return findIndexIn(this, test) >= 0;

	/** Whether `test` accepts every element, true for an empty span; it stops at the first it rejects. */
	public inline function all(test:T->Bool):Bool
		return allIn(this, test);

	/** How many elements `test` accepts. */
	public inline function count(test:T->Bool):Int
		return countIn(this, test);

	/** The first element `test` accepts, or null. */
	public inline function find(test:T->Bool):Null<T>
		return findIn(this, test);

	/** The index of the first element `test` accepts, or -1. */
	public inline function findIndex(test:T->Bool):Int
		return findIndexIn(this, test);

	/** `combine` applied to each element and the result so far, from `initial`, in order. */
	public inline function fold<R>(initial:R, combine:(R, T) -> R):R
		return foldIn(this, initial, combine);

	/** A new array of the elements `test` accepts, in order. */
	public inline function filter(test:T->Bool):Array<T>
		return filterIn(this, test);

	/** A new array of what `transform` gives for each element, in order. */
	public inline function map<S>(transform:T->S):Array<S>
		return mapIn(this, transform);

	/** The elements, in order. */
	public inline function iterator():SpanIterator<T>
		return SpanIterator<T>(this.array, this.offset, this.offset + this.length);

	/** Where the elements lie, for `Span.copyFrom`. */
	internal inline function view():SpanView<T>
		return this;
}

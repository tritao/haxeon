package std.collections;

import std.collections.Span.SpanIterator;
import std.collections.Span.SpanView;
import std.collections.Span.outsideSpan;
import std.collections.Span.sliceOf;
import std.collections.Span.viewOf;

/**
 * `length` consecutive elements of an `Array<T>`, seen only to read. It is a `Span` without its writes, and as cheap: a
 * value of three words that allocates nothing to make, slice or pass. It is a view and not a snapshot, so a write to the
 * array, or through a `Span` of it, shows here. `toArray()` copies.
 */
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

	/** The elements, in order. */
	public inline function iterator():SpanIterator<T>
		return SpanIterator<T>(this.array, this.offset, this.offset + this.length);

	/** Where the elements lie, for `Span.copyFrom`. */
	internal inline function view():SpanView<T>
		return this;
}

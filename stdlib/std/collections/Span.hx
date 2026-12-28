package std.collections;

import std.RuntimeError;
import std.RuntimeErrorKind;

/**
 * `length` consecutive elements of an `Array<T>`, read and written in place: a write through the span is a write to the
 * array. Indices count from the span's start, and an index or range outside the span throws `RuntimeError`
 * (`IndexOutOfBounds`). A span converts implicitly to a `ReadonlySpan`.
 *
 * A span is a value of three words, no object: making, slicing and passing one allocates nothing, whatever `T` is, and
 * copying one copies where it points, never the elements. It keeps its bounds when the array grows; if the array shrinks
 * below them, reaching a removed element throws.
 *
 * It is a borrowed view (`@:borrowedView`): it stays in locals, arguments and results, and storing one, or reading one after
 * an `await`, is an error (E1037). Keep the array, and the numbers that say which part of it.
 *
 * It is an abstract of the struct `SpanView`, as `std.memory.ArenaSlice` is of its own, so its methods are made for each
 * `T`: a generic struct's methods share one body, which would box each number or struct they read. `runtime.memory.Span`
 * is another type, over native memory.
 */
@:borrowedView
abstract Span<T>(SpanView<T>) {
	/** The number of elements. */
	public var length(get, never):Int;

	internal inline function new(view:SpanView<T>)
		this = view;

	/**
	 * The `length` elements of `array` from `offset`: from the start by default, and to the array's end. A range outside the
	 * array throws.
	 */
	public static inline function of<T>(array:Array<T>, offset:Int = 0, ?length:Int):Span<T>
		return Span<T>(viewOf(array, offset, length));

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

	/** Sets the element at `index` to `value`, and gives `value`. */
	@:arrayAccess public inline function set(index:Int, value:T):T {
		if (index < 0 || index >= this.length)
			outsideSpan(index, this.length);
		return this.array[this.offset + index] = value;
	}

	/** Sets every element to `value`. */
	public function fill(value:T):Void {
		final array = this.array, start = this.offset;
		for (index in start...start + this.length)
			array[index] = value;
	}

	/**
	 * Copies the elements of `source` over the first of this span's; the rest stay as they are. The two may overlap in one
	 * array. A source longer than this span throws, and nothing is copied.
	 */
	public function copyFrom(source:ReadonlySpan<T>):Void {
		final from = source.view(), count = from.length;
		if (count > this.length)
			outsideRange(0, count, this.length);
		final target = this.array, elements = from.array, to = this.offset, start = from.offset;
		// Towards the side the source lies on, so that within one array no element is overwritten before it is read.
		if (to <= start)
			for (index in 0...count)
				target[to + index] = elements[start + index];
		else {
			var index = count;
			while (--index >= 0)
				target[to + index] = elements[start + index];
		}
	}

	/** The `length` elements from `start`, to the end by default, as a span of the same array. A range outside this one throws. */
	public inline function slice(start:Int, ?length:Int):Span<T>
		return Span<T>(sliceOf(this, start, length));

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

	/** The same elements, seen only to read; a span converts to them implicitly. */
	@:to public inline function asReadonly():ReadonlySpan<T>
		return ReadonlySpan<T>(this);
}

/** Where a span's elements lie: `Span` and `ReadonlySpan` are one of these, a struct, so making one makes no object. */
@:borrowedView
struct SpanView<T> {
	/** The array the elements lie in. */
	internal final array:Array<T>;

	/** Where in `array` the first one lies. */
	internal final offset:Int;

	/** The number of elements. */
	internal final length:Int;

	internal inline function new(array:Array<T>, offset:Int, length:Int) {
		this.array = array;
		this.offset = offset;
		this.length = length;
	}
}

/** The elements of a span in order, which `Span.iterator()` and `ReadonlySpan.iterator()` give. */
final class SpanIterator<T> {
	final array:Array<T>;
	final end:Int;
	var position:Int;

	internal inline function new(array:Array<T>, start:Int, end:Int) {
		this.array = array;
		this.end = end;
		this.position = start;
	}

	/** Whether `next()` has an element to give. */
	public inline function hasNext():Bool
		return position < end;

	/** The next element; call it only after `hasNext()` answered true. */
	public inline function next():T
		return array[position++];
}

/** The checked view of `length` elements of `array` from `offset`, to its end when `length` is null. */
internal inline function viewOf<T>(array:Array<T>, offset:Int, length:Null<Int>):SpanView<T> {
	final count = length ?? array.length - offset;
	checkRange(offset, count, array.length);
	return SpanView<T>(array, offset, count);
}

/** The checked view of `length` elements of `view` from `start`, to its end when `length` is null. */
internal inline function sliceOf<T>(view:SpanView<T>, start:Int, length:Null<Int>):SpanView<T> {
	final count = length ?? view.length - start;
	checkRange(start, count, view.length);
	return SpanView<T>(view.array, view.offset + start, count);
}

// The queries of both spans. They are functions of the view, not methods: a span also passed to a function would be boxed
// once to be the receiver of a method that is not inlined.

/** The first index from `from`, counted from the end when negative, of an element equal to `value`, or -1. */
internal function firstIndexIn<T>(view:SpanView<T>, value:T, from:Int):Int {
	var index = from >= 0 ? from : from + view.length < 0 ? 0 : from + view.length;
	while (index < view.length) {
		if (view.array[view.offset + index] == value)
			return index;
		index++;
	}
	return -1;
}

/** The last index up to `from`, counted from the end when negative, of an element equal to `value`, or -1. */
internal function lastIndexIn<T>(view:SpanView<T>, value:T, from:Int):Int {
	var index = from < 0 ? from + view.length : from < view.length ? from : view.length - 1;
	while (index >= 0) {
		if (view.array[view.offset + index] == value)
			return index;
		index--;
	}
	return -1;
}

internal function findIndexIn<T>(view:SpanView<T>, test:T->Bool):Int {
	for (index in 0...view.length)
		if (test(view.array[view.offset + index]))
			return index;
	return -1;
}

internal function findIn<T>(view:SpanView<T>, test:T->Bool):Null<T> {
	for (index in 0...view.length) {
		final value = view.array[view.offset + index];
		if (test(value))
			return value;
	}
	return null;
}

internal function allIn<T>(view:SpanView<T>, test:T->Bool):Bool {
	for (index in 0...view.length)
		if (!test(view.array[view.offset + index]))
			return false;
	return true;
}

internal function countIn<T>(view:SpanView<T>, test:T->Bool):Int {
	var result = 0;
	for (index in 0...view.length)
		if (test(view.array[view.offset + index]))
			result++;
	return result;
}

internal function foldIn<T, R>(view:SpanView<T>, initial:R, combine:(R, T) -> R):R {
	var result = initial;
	for (index in 0...view.length)
		result = combine(result, view.array[view.offset + index]);
	return result;
}

internal function filterIn<T>(view:SpanView<T>, test:T->Bool):Array<T> {
	final result:Array<T> = [];
	for (index in 0...view.length) {
		final value = view.array[view.offset + index];
		if (test(value))
			result.push(value);
	}
	return result;
}

internal function mapIn<T, S>(view:SpanView<T>, transform:T->S):Array<S>
	return [for (index in 0...view.length) transform(view.array[view.offset + index])];

/** Throws unless `count` elements from `start` lie in `length`; the sum could overflow, so it is not taken. */
internal inline function checkRange(start:Int, count:Int, length:Int):Void
	if (start < 0 || count < 0 || start > length || count > length - start)
		outsideRange(start, count, length);

/** Throws the error of an index outside a span, out of line so that each inlined access stays small. */
@:noReturn internal function outsideSpan(index:Int, length:Int):Void
	throw RuntimeError(RuntimeErrorKind.IndexOutOfBounds, 'Span index $index is out of bounds for length $length');

/** Throws the error of a range outside an array or a span. */
@:noReturn internal function outsideRange(start:Int, count:Int, length:Int):Void
	throw RuntimeError(RuntimeErrorKind.IndexOutOfBounds,
		'Span range $start+$count is out of bounds for length $length');

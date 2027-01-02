package runtime.memory;

import std.RuntimeError;
import std.RuntimeErrorKind;

/**
	`length` elements of `T` from `base`: memory read as an array is, each element checked against the length. `owner`
	keeps the memory alive: the collector finds a block only from its start, so a span over part of a block (one column of
	several packed together) holds the block's start there, and the span reaches its memory for as long as it lives.
	A span over memory the collector does not own (a native buffer) has a null owner, and whatever holds that memory
	keeps it alive.

	`base`, `length` and `owner` are the first fields, in that order: the runtime reads a span's element in one operation
	by the first two (HashLink's `vspan`). A subclass adds its fields after them. Only the span and its subclasses change
	them, as the constructor sets them: whatever makes a span vouches that `length` elements lie at `base`, inside the
	block `owner` starts.

	Every target has spans: HashLink reads an element with `vspan`, both Wasm backends with the same unsigned check and a
	load from linear memory. `at`, `set`, `slice` and `toArray` are `SpanMethods`. `NativeSpan` is a span whose reads also
	check that native code has not closed its memory.

	A parameter marked `@:scoped` borrows its span only for the call: the function may read, slice and copy it and pass it
	to another `@:scoped` parameter, but the compiler rejects every use that could keep it past the call (E1036). A
	caller may so lend a span whose memory lives only as long as the call, as `NativeSpan.borrow` does.
 */
@:using(runtime.memory.Span.SpanMethods)
class Span<T> {
	/** Where element 0 lies. */
	public var base(default, null):RawPtr<T>;

	/** How many elements lie at `base`. */
	public var length(default, null):Int;

	/** The start of the block `base` lies in, which keeps it alive; null for memory the collector does not own. */
	public var owner(default, null):RawPtr<Dynamic>;

	/**
		A span over the `length` elements at `base`, inside the block `owner` starts (null for memory the collector does
		not own), which the caller vouches for.
	 */
	public unsafe function new(base:RawPtr<T>, length:Int, owner:RawPtr<Dynamic>) {
		this.base = base;
		this.length = length;
		this.owner = owner;
	}

	/**
		Element `index`. An index outside `0...length` raises an out-of-bounds error, as an array read does. The compiler
		expands each call into one read, by the element type at the call.
	 */
	public extern function get(index:Int):T;
}

/**
	The span methods that need the element's layout: `span.at(index)`, `span.set(index, value)`, `span.slice(start, count)`
	and `span.toArray()`. A generic class's own methods are typed with `T` erased, which has no layout, so they are static
	extensions of every span (`@:using`), specialised for the element type at each call as a generic function is. Each
	borrows its span only for the call (`@:scoped`), so a scoped span has them too; the slice of a scoped span is scoped as
	long as it.
 */
class SpanMethods {
	/**
		The address of element `index` of `span`, checked as `get` checks it. The address stays valid only as long as the
		memory does; reading through it is not checked again.
	 */
	public static function at<T>(@:scoped span:Span<T>, index:Int):RawPtr<T> {
		if (index < 0 || index >= span.length)
			outOfBounds(index, span.length);
		return unsafe {
			span.base.offset(index)
		};
	}

	/**
		Stores `value` as element `index` of `span`, checked as `get` checks it: the write `get` reads back. Each call
		expands in place into the check and one store, by the element type at the call.
	 */
	public static inline function set<T>(@:scoped span:Span<T>, index:Int, value:T):Void {
		if (index < 0 || index >= span.length)
			outOfBounds(index, span.length);
		unsafe {
			span.base.offset(index).store(value);
		}
	}

	/**
		The `count` elements of `span` from `start`: a span over the same memory with the same owner, so that it keeps the
		block alive as `span` does. A range outside `0...length` raises an out-of-bounds error.
	 */
	public static function slice<T>(@:scoped span:Span<T>, start:Int, count:Int):Span<T> {
		var length = span.length;
		if (start < 0 || count < 0 || start > length || count > length - start)
			throw new RuntimeError(RuntimeErrorKind.IndexOutOfBounds,
				'Span range $start+$count is out of bounds for length $length');
		return unsafe {
			new Span<T>(count == 0 ? span.base : span.base.offset(start), count, span.owner)
		};
	}

	/** Raises the out-of-bounds error of `index`, out of line so that each inlined `set` stays small. */
	@:noReturn static function outOfBounds(index:Int, length:Int):Void
		throw new RuntimeError(RuntimeErrorKind.IndexOutOfBounds,
			'Span index $index is out of bounds for length $length');

	/** Copies the elements of `span` into a new array. */
	public static function toArray<T>(@:scoped span:Span<T>):Array<T>
		return [for (index in 0...span.length) span.get(index)];
}

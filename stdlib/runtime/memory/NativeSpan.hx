package runtime.memory;

/**
	A NativeSpan's storage: a `Span` over native memory, which the collector does not own (its `owner` is null), and the
	owner whose closing ends the memory. `lifetimeOwner` comes after the span's fields, so the runtime reads the elements
	as it reads any span's.
 **/
@:noWarning("throw-non-exception")
class NativeSpanView<T> extends Span<T> {
	/** What owns the memory, or null when nothing can close it. */
	public final lifetimeOwner:Null<NativeSpanOwner>;

	/**
	 * A view of `length` elements at `base`, owned by `lifetimeOwner`. Throws for a negative length, or elements without
	 * an address.
	 */
	public unsafe function new(base:RawPtr<T>, length:Int, lifetimeOwner:Null<NativeSpanOwner>) {
		if (length < 0)
			throw new Exception("Native span length must not be negative");
		if (length > 0 && base.isNull())
			throw new Exception("Native span with elements needs an address");
		super(base, length, RawPtr.nullPtr());
		this.lifetimeOwner = lifetimeOwner;
	}

	/** Whether the memory may still be read: there is no owner, or it is not closed. */
	public function isOpen():Bool {
		var current = lifetimeOwner;
		return current == null || !current.isClosed();
	}

	/** Throws unless the memory may still be read. */
	public function checkOpen():Void {
		if (!isOpen())
			throw new Exception("Native span's owner is closed");
	}

	/** Throws when this view already has an owner other than `owner`. */
	public function checkOwner(owner:NativeSpanOwner):Void {
		if (owner == null)
			throw new Exception("Native span owner is required");
		var current = lifetimeOwner;
		if (current != null && current != owner)
			throw new Exception("Native span already has another owner");
	}
}

/**
	A borrowed, read-only view of `length()` consecutive fixed-layout values in
	native memory: a pointer and a count, with no copy. A native span is a
	`Span` (`asSpan`) whose reads are also refused once its owner, when it has
	one, is closed. Reads out of bounds raise `RuntimeError(IndexOutOfBounds)`,
	as a span's and an array's do. The memory belongs to native code; a span
	never frees it and does not keep it alive beyond its owner.

	`get` reads scalar and Flat record elements. Native records are
	address-only: use `at` for an element's address. FFI functions declared
	with `@span("count_symbol")` return spans, and functions with `@in_array`
	parameters have a `_span` companion that passes `@:scoped` spans to native
	code without copying.

	`borrow` (`NativeSpanMethods`) checks the owner once and lends the
	elements to a callback as a `@:scoped` `Span`, whose reads check only their
	bounds: the compiler proves the span is not kept past the callback (ADR 0029
	decision 8), and the owner refuses to close until the callback returns.
 **/
@:using(runtime.memory.NativeSpan.NativeSpanMethods)
abstract NativeSpan<T>(NativeSpanView<T>) {
	/** Borrows `length` values at `data`, readable while `owner` (when given) is open. */
	public inline unsafe function new(data:RawPtr<T>, length:Int, ?owner:NativeSpanOwner)
		this = new NativeSpanView<T>(data, length, owner);

	/** The number of elements. */
	public inline function length():Int
		return this.length;

	/** Whether the elements may still be read. */
	public inline function isOpen():Bool
		return this.isOpen();

	/** The element at `index`. */
	public inline function get(index:Int):T
		return unsafe {
			at(index).load()
		};

	/** The address of the element at `index`; valid while the span is open. */
	public inline function at(index:Int):RawPtr<T> {
		this.checkOpen();
		return unsafe {
			asSpan().at(index)
		};
	}

	/** The address of the first element, unchecked; valid while the span is open. */
	public inline unsafe function data():RawPtr<T>
		return this.base;

	/** The `count` elements from `start`, borrowing from the same owner. */
	public inline function slice(start:Int, count:Int):NativeSpan<T> {
		this.checkOpen();
		return unsafe {
			new NativeSpan<T>(asSpan().slice(start, count).base, count, this.lifetimeOwner)
		};
	}

	/** The span, readable only while `owner` is open. A span that already has another owner keeps it and throws. */
	public inline function ownedBy(owner:NativeSpanOwner):NativeSpan<T> {
		this.checkOwner(owner);
		return unsafe {
			new NativeSpan<T>(this.base, this.length, owner)
		};
	}

	/** Copies the elements into a new array. */
	public inline function toArray():Array<T> {
		this.checkOpen();
		var base = this.base;
		return unsafe {
			[for (index in 0...this.length) base.offset(index).load()]
		};
	}

	/** The owner whose closing ends the memory, for `borrow` to hold open. */
	@:allow(runtime.memory.NativeSpanMethods)
	inline function lifetimeOwner():Null<NativeSpanOwner>
		return this.lifetimeOwner;

	/**
		The elements as a plain `Span`, without a copy. Its reads check their bounds but not the owner, so, as `data()`,
		it is valid only while this span is open.
	 **/
	public inline unsafe function asSpan():Span<T>
		return this;
}

/**
	The native span methods that take a callback: a static extension of every native span (`@:using`), whose callback is
	typed from the call as a generic function's is.
 **/
class NativeSpanMethods {
	/**
		Calls `body` with the elements of `span` as a `Span`, after checking once that its owner is open, and returns what
		`body` returns. The span is `@:scoped`: `body` may read, slice and copy it and pass it to other `@:scoped`
		parameters (an FFI function's `_span` companion among them), but the compiler rejects keeping it past the call, so
		its reads check only their bounds. The owner stays open while `body` runs: its `dispose()` throws until the
		borrow returns or throws.
	 **/
	public static inline function borrow<T, R>(span:NativeSpan<T>, body:(@:scoped span:Span<T>) -> R):R {
		var owner = span.lifetimeOwner();
		if (owner == null)
			return body(unsafe {
				span.asSpan()
			});
		owner.enterBorrow();
		defer owner.leaveBorrow();
		return body(unsafe {
			span.asSpan()
		});
	}
}

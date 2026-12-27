package runtime.memory;

import std.Disposable;

/**
	Something that owns native memory spans borrow. A span reads only while its owner is open; `dispose()` closes the
	owner, once, and then calls `release()`, where a subclass frees the memory. Closing is refused while a
	`NativeSpan.borrow` of one of its spans runs, since the callback's `@:scoped` span reads without checking the owner:
	`dispose()` throws instead, and the memory stays open until the borrow returns.
 **/
@:noWarning("throw-non-exception")
abstract class NativeSpanOwner implements Disposable {
	var closed = false;

	/** How many borrows of this owner's spans are running, nested or not. */
	var borrows = 0;

	function new() {}

	/** Whether the owner has released the memory, so its spans may no longer read it. */
	public final function isClosed():Bool return closed;

	/** Whether a borrow of one of this owner's spans is running, so the owner cannot close. */
	public final function isBorrowed():Bool return borrows > 0;

	/**
		Closes the owner and calls `release()`; closing a closed owner does nothing. Throws, leaving the owner open, while a
		borrow of one of its spans runs.
	 **/
	public final function dispose():Void {
		if (closed)
			return;
		if (borrows > 0)
			throw new Exception("Native span owner cannot close while a borrow of its memory runs");
		closed = true;
		release();
	}

	/** Frees the memory, once, when the owner closes. Does nothing unless a subclass frees memory here. */
	function release():Void {}

	/** Starts a borrow: throws when the owner is closed. Each call is paired with one `leaveBorrow`. */
	@:allow(runtime.memory.NativeSpanMethods)
	final function enterBorrow():Void {
		if (closed)
			throw new Exception("Native span's owner is closed");
		borrows++;
	}

	@:allow(runtime.memory.NativeSpanMethods)
	final function leaveBorrow():Void borrows--;
}

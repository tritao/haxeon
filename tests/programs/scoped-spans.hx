import runtime.memory.NativeArena;
import runtime.memory.NativeSpan;
import runtime.memory.NativeSpanOwner;
import runtime.memory.RawPtr;
import runtime.memory.Span;

/** A span with fields of its own after the span's. */
class Counted extends Span<Int32> {
	public var reads = 0;

	public unsafe function new(base:RawPtr<Int32>, length:Int)
		super(base, length, RawPtr.nullPtr());
}

/** An owner a test closes. */
class Owner extends NativeSpanOwner {
	public function new()
		super();
}

/** The sum of a span it only borrows. */
function sum(@:scoped span:Span<Int32>):Int {
	var total = 0;
	for (index in 0...span.length)
		total += span.get(index);
	return total;
}

/** The first element of any borrowed span, read where its element type is a parameter. */
function first<T>(@:scoped span:Span<T>):T
	return span.get(0);

/** Halves of a borrowed span, each borrowed in turn: slices of a scoped span are scoped too. */
function halves(@:scoped span:Span<Int32>):Int {
	var half = span.length >> 1;
	var low = span.slice(0, half), high = span.slice(half, span.length - half);
	return sum(low) * 100 + sum(high);
}

/** Walks a borrowed span by rebinding a local to ever shorter slices. */
function walk(@:scoped span:Span<Int32>):Int {
	var rest = span, steps = 0;
	while (rest.length > 0) {
		steps += rest.get(0);
		rest = rest.slice(1, rest.length - 1);
	}
	return steps;
}

/** Calls `body` with `length` ints 1, 2, ... in memory that lives only for the call. */
function lend(arena:NativeArena, length:Int, body:(@:scoped span:Span<Int32>) -> Int):Int {
	var ints:RawPtr<Int32> = arena.alloc(length);
	var span = unsafe {
		for (index in 0...length)
			ints.offset(index).store(index + 1);
		new Span<Int32>(ints, length, RawPtr.nullPtr());
	};
	return body(span);
}

/** Whether `action` raises the out-of-bounds error every target raises for a span or an array. */
function outOfBounds(action:() -> Void):Bool {
	try {
		action();
	} catch (error:RuntimeError) {
		return error.kind == RuntimeErrorKind.IndexOutOfBounds;
	}
	return false;
}

/** Whether `action` throws the error a closed native span's borrow throws. */
function closed(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

/** Scoped spans read, sliced, copied, compared and lent on, inside the call that lends them. */
function scoped(arena:NativeArena):Int {
	if (lend(arena, 4, sum) != 10 || lend(arena, 4, halves) != 3 * 100 + 7 || lend(arena, 4, walk) != 10)
		return 1;
	if (lend(arena, 3, span -> first(span) + unsafe {
		span.at(2).load()
	} +span.toArray().length) != 1 + 3 + 3)
		return 2;
	// A lambda the standard library only calls may capture a scoped span: `filter` does not keep its callback. This
	// program's own callbacks may be kept (its package lets them escape), so it captures none in them.
	var picked = lend(arena, 5, span -> [0, 2, 4].filter(index -> span.get(index) > 1).length);
	if (picked != 2)
		return 3;
	if (lend(arena, 2, outer -> sum(outer) * 10 + lend(arena, 3, sum)) != 3 * 10 + 6)
		return 4;
	if (lend(arena, 3, span -> span.slice(1, 2) == span ? 0 : first(span.slice(1, 2))) != 2)
		return 5;
	// Bounds still hold in a scoped span.
	if (!outOfBounds(() -> lend(arena, 2, span -> span.get(2))) || !outOfBounds(() -> lend(arena, 2,
		span -> span.slice(1, 2).length)))
		return 6;
	unsafe {
		var counted = new Counted(arena.alloc(2), 2);
		counted.base.store(7);
		counted.base.offset(1).store(8);
		if (sum(counted) != 15 || halves(counted) != 7 * 100 + 8)
			return 7;
		var floats:RawPtr<Float> = arena.alloc(2);
		floats.store(1.5);
		floats.offset(1).store(2.5);
		if (first(new Span<Float>(floats.offset(1), 1, RawPtr.nullPtr())) != 2.5)
			return 8;
	}
	return 0;
}

/** Native spans lent as scoped spans: their owner is checked once, when the borrow starts. */
function borrowed(arena:NativeArena):Int {
	var ints:RawPtr<Int32> = arena.alloc(4);
	unsafe {
		for (index in 0...4)
			ints.offset(index).store((index + 1) * 10);
	}
	var owner = new Owner(),
		native = unsafe {
			new NativeSpan<Int32>(ints, 4)
		}.ownedBy(owner);
	if (native.borrow(sum) != 100 || native.borrow(span -> halves(span.slice(1, 2))) != 2000 + 30)
		return 20;
	var total = 0;
	native.borrow(span -> {
		total += walk(span);
	});
	if (total != 100)
		return 21;
	var part = native.slice(1, 2);
	if (part.borrow(span -> first(span)) != 20)
		return 22;
	// Borrows nest, and the inner callback may capture the outer span: `borrow` does not keep its callback.
	if (native.borrow(outer -> part.borrow(inner -> sum(outer) + sum(inner))) != 100 + 50)
		return 24;
	// The owner refuses to close while a borrow runs, nested or not, so the scoped span stays readable to the end.
	var refused = native.borrow(outer -> {
		var inner = part.borrow(span -> closed(() -> owner.dispose()) && owner.isBorrowed() ? sum(span) : -1);
		inner + (closed(() -> owner.dispose()) ? sum(outer) : -1);
	});
	if (refused != 50 + 100 || owner.isClosed() || owner.isBorrowed())
		return 25;
	// A callback that throws ends its borrow too.
	if (!closed(() -> native.borrow(span -> part.borrow(inner -> inner.length > 0 ? throw "failed" : 0)))
		|| owner.isBorrowed())
		return 26;
	owner.dispose();
	if (!owner.isClosed())
		return 27;
	owner.dispose();
	if (!closed(() -> native.borrow(sum)) || !closed(() -> part.borrow(span -> span.length)) || owner.isBorrowed())
		return 23;
	// A native span without an owner lends its span without a guard to hold.
	if (unsafe {
		new NativeSpan<Int32>(ints, 2)
	}.borrow(sum) != 30)
		return 28;
	return 0;
}

function main():Int {
	var arena = new NativeArena(1024);
	var failed = scoped(arena);
	if (failed == 0)
		failed = borrowed(arena);
	arena.dispose();
	return failed == 0 ? 42 : failed;
}

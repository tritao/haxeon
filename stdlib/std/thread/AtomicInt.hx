package std.thread;

import runtime.NativeHandle;

#if wasm
/**
 * An atomic 32-bit signed integer cell.
 *
 * On Wasm, modules run on one thread, so reads and updates operate directly on a single integer without synchronization.
 */
@:threadSafe
class AtomicInt {
	var value:Int;

	/** Creates an atomic integer initialized to `initial` (defaults to `0`). */
	public function new(initial:Int = 0)
		value = initial;

	/** Reads the current value. */
	public function load():Int
		return value;

	/** Writes `value` into the cell. */
	public function store(value:Int):Void
		this.value = value;

	/** Replaces the stored value with `value` and returns the previous value. */
	public function exchange(value:Int):Int {
		var previous = this.value;
		this.value = value;
		return previous;
	}

	/** Adds `delta` to the stored value and returns the previous value. */
	public function fetchAdd(delta:Int):Int {
		var previous = value;
		value += delta;
		return previous;
	}

	/** Subtracts `delta` from the stored value and returns the previous value. */
	public function fetchSub(delta:Int):Int
		return fetchAdd(-delta);

	/** Adds `1` to the stored value and returns the new value. */
	public function increment():Int
		return fetchAdd(1) + 1;

	/** Subtracts `1` from the stored value and returns the new value. */
	public function decrement():Int
		return fetchAdd(-1) - 1;

	/**
	 * Replaces the stored value with `desired` if it currently equals `expected`.
	 * Returns `true` when the replacement took place, `false` otherwise.
	 */
	public function compareExchange(expected:Int, desired:Int):Bool {
		if (value != expected)
			return false;
		value = desired;
		return true;
	}
}
#else

/**
 * A lock-free atomic 32-bit signed integer cell safe to share across threads.
 *
 * All operations use sequentially consistent memory ordering.
 */
@:threadSafe
class AtomicInt {
	final handle:runtime.NativeHandle<"hx_atomic_int">;

	/** Creates an atomic integer initialized to `initial` (defaults to `0`). */
	public function new(initial:Int = 0)
		handle = nativeAtomicIntCreate(initial);

	/** Atomically reads the current value. */
	public function load():Int
		return nativeAtomicIntLoad(handle);

	/** Atomically writes `value` into the cell. */
	public function store(value:Int):Void
		nativeAtomicIntStore(handle, value);

	/** Atomically replaces the stored value with `value` and returns the previous value. */
	public function exchange(value:Int):Int
		return nativeAtomicIntExchange(handle, value);

	/** Atomically adds `delta` to the stored value and returns the previous value. */
	public function fetchAdd(delta:Int):Int
		return nativeAtomicIntFetchAdd(handle, delta);

	/** Atomically subtracts `delta` from the stored value and returns the previous value. */
	public function fetchSub(delta:Int):Int
		return nativeAtomicIntFetchAdd(handle, -delta);

	/** Atomically adds `1` to the stored value and returns the new value. */
	public function increment():Int
		return nativeAtomicIntFetchAdd(handle, 1) + 1;

	/** Atomically subtracts `1` from the stored value and returns the new value. */
	public function decrement():Int
		return nativeAtomicIntFetchAdd(handle, -1) - 1;

	/**
	 * Atomically replaces the stored value with `desired` if it currently equals `expected`.
	 * Returns `true` when the replacement took place, `false` otherwise.
	 */
	public function compareExchange(expected:Int, desired:Int):Bool
		return nativeAtomicIntCompareExchange(handle, expected, desired);
}

@:hlNative("haxeon_runtime", "__atomic_int_create")
internal extern function nativeAtomicIntCreate(initial:Int):runtime.NativeHandle<"hx_atomic_int">;

@:hlNative("haxeon_runtime", "__atomic_int_load")
internal extern function nativeAtomicIntLoad(cell:runtime.NativeHandle<"hx_atomic_int">):Int;

@:hlNative("haxeon_runtime", "__atomic_int_store")
internal extern function nativeAtomicIntStore(cell:runtime.NativeHandle<"hx_atomic_int">, value:Int):Void;

@:hlNative("haxeon_runtime", "__atomic_int_exchange")
internal extern function nativeAtomicIntExchange(cell:runtime.NativeHandle<"hx_atomic_int">, value:Int):Int;

@:hlNative("haxeon_runtime", "__atomic_int_fetch_add")
internal extern function nativeAtomicIntFetchAdd(cell:runtime.NativeHandle<"hx_atomic_int">, delta:Int):Int;

@:hlNative("haxeon_runtime", "__atomic_int_compare_exchange")
internal extern function nativeAtomicIntCompareExchange(cell:runtime.NativeHandle<"hx_atomic_int">, expected:Int,
		desired:Int):Bool;
#end

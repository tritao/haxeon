package std.thread;

import runtime.NativeHandle;

#if wasm
/**
 * An atomic boolean cell.
 *
 * On Wasm, modules run on one thread, so reads and updates operate directly on a single boolean without synchronization.
 */
@:threadSafe
class AtomicBool {
	var value:Bool;

	/** Creates an atomic boolean initialized to `initial` (defaults to `false`). */
	public function new(initial:Bool = false)
		value = initial;

	/** Reads the current value. */
	public function load():Bool
		return value;

	/** Writes `value` into the cell. */
	public function store(value:Bool):Void
		this.value = value;

	/** Replaces the stored value with `value` and returns the previous value. */
	public function exchange(value:Bool):Bool {
		var previous = this.value;
		this.value = value;
		return previous;
	}

	/**
	 * Replaces the stored value with `desired` if it currently equals `expected`.
	 * Returns `true` when the replacement took place, `false` otherwise.
	 */
	public function compareExchange(expected:Bool, desired:Bool):Bool {
		if (value != expected)
			return false;
		value = desired;
		return true;
	}
}
#else

/**
 * A lock-free atomic boolean cell safe to share across threads.
 *
 * All operations use sequentially consistent memory ordering.
 */
@:threadSafe
class AtomicBool {
	final handle:runtime.NativeHandle<"hx_atomic_bool">;

	/** Creates an atomic boolean initialized to `initial` (defaults to `false`). */
	public function new(initial:Bool = false)
		handle = nativeAtomicBoolCreate(initial);

	/** Atomically reads the current value. */
	public function load():Bool
		return nativeAtomicBoolLoad(handle);

	/** Atomically writes `value` into the cell. */
	public function store(value:Bool):Void
		nativeAtomicBoolStore(handle, value);

	/** Atomically replaces the stored value with `value` and returns the previous value. */
	public function exchange(value:Bool):Bool
		return nativeAtomicBoolExchange(handle, value);

	/**
	 * Atomically replaces the stored value with `desired` if it currently equals `expected`.
	 * Returns `true` when the replacement took place, `false` otherwise.
	 */
	public function compareExchange(expected:Bool, desired:Bool):Bool
		return nativeAtomicBoolCompareExchange(handle, expected, desired);
}

@:hlNative("haxeon_runtime", "__atomic_bool_create")
internal extern function nativeAtomicBoolCreate(initial:Bool):runtime.NativeHandle<"hx_atomic_bool">;

@:hlNative("haxeon_runtime", "__atomic_bool_load")
internal extern function nativeAtomicBoolLoad(cell:runtime.NativeHandle<"hx_atomic_bool">):Bool;

@:hlNative("haxeon_runtime", "__atomic_bool_store")
internal extern function nativeAtomicBoolStore(cell:runtime.NativeHandle<"hx_atomic_bool">, value:Bool):Void;

@:hlNative("haxeon_runtime", "__atomic_bool_exchange")
internal extern function nativeAtomicBoolExchange(cell:runtime.NativeHandle<"hx_atomic_bool">, value:Bool):Bool;

@:hlNative("haxeon_runtime", "__atomic_bool_compare_exchange")
internal extern function nativeAtomicBoolCompareExchange(cell:runtime.NativeHandle<"hx_atomic_bool">, expected:Bool,
		desired:Bool):Bool;
#end

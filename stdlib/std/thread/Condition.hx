package std.thread;

import runtime.NativeHandle;

#if wasm
/**
 * A condition variable on a Wasm module, which runs on one thread: its lock never waits, and no other thread can signal,
 * so a wait that has to wait cannot end. `wait` without a timeout throws rather than hang; with one it gives up at once.
 */
@:threadSafe
class Condition {
	/** A condition with its own lock, not held. */
	public function new() {}

	/** Takes the lock: at once, on one thread. */
	public function acquire():Void {}

	/** Gives back the lock once. */
	public function release():Void {}

	/** Wakes one thread waiting: there is none, on one thread. */
	public function signal():Void {}

	/** Wakes every thread waiting: there is none, on one thread. */
	public function broadcast():Void {}

	/** Waits for a signal, which no other thread can give: throws without a timeout, and gives up at once with one. */
	public function wait(timeoutSeconds:Float = -1):Bool {
		if (timeoutSeconds < 0)
			throw Exception("a wait without a timeout would never end on one thread");
		return false;
	}

	/** Runs `action` holding the lock: at once, on one thread. Its result. */
	public function with<T>(action:() -> T):T
		return action();

	/** Runs `action` holding the lock: at once, on one thread. */
	public function withVoid(action:() -> Void):Void
		action();
}
#else

/**
 * A condition variable with its own recursive lock: a thread holding the lock waits until another signals, for a change
 * to the state the lock guards.
 */
@:threadSafe
class Condition {
	final handle:runtime.NativeHandle<"hl_condition">;

	/** A condition with its own lock, not held. */
	public function new()
		handle = nativeConditionAlloc();

	/** Takes the lock, waiting while another thread holds it. A thread may take it again; each take needs its `release`. */
	public function acquire():Void
		nativeConditionAcquire(handle);

	/** Gives back the lock once. */
	public function release():Void
		nativeConditionRelease(handle);

	/** Wakes one thread waiting in `wait`, if any. */
	public function signal():Void
		nativeConditionSignal(handle);

	/** Wakes every thread waiting in `wait`. */
	public function broadcast():Void
		nativeConditionBroadcast(handle);

	/**
	 * With the lock held, gives it back, waits for a `signal` or `broadcast` and takes the lock again: whether it was
	 * woken, or gave up after `timeoutSeconds` (negative: without limit). A wait can also end spuriously, so check the
	 * state it waits for in a loop.
	 */
	public function wait(timeoutSeconds:Float = -1):Bool {
		if (timeoutSeconds < 0) {
			nativeConditionWait(handle);
			return true;
		}
		return nativeConditionTimedWait(handle, timeoutSeconds);
	}

	/** Runs `action` holding the lock and gives the lock back however `action` ends: its result. */
	public function with<T>(action:() -> T):T {
		acquire();
		defer release();
		return action();
	}

	/** Runs `action` holding the lock and gives the lock back however `action` ends. */
	public function withVoid(action:() -> Void):Void {
		acquire();
		defer release();
		action();
	}
}

@:hlNative("std", "condition_alloc")
internal extern function nativeConditionAlloc():runtime.NativeHandle<"hl_condition">;

@:hlNative("std", "condition_acquire")
internal extern function nativeConditionAcquire(condition:runtime.NativeHandle<"hl_condition">):Void;

@:hlNative("std", "condition_release")
internal extern function nativeConditionRelease(condition:runtime.NativeHandle<"hl_condition">):Void;

@:hlNative("std", "condition_signal")
internal extern function nativeConditionSignal(condition:runtime.NativeHandle<"hl_condition">):Void;

@:hlNative("std", "condition_broadcast")
internal extern function nativeConditionBroadcast(condition:runtime.NativeHandle<"hl_condition">):Void;

@:hlNative("std", "condition_wait")
internal extern function nativeConditionWait(condition:runtime.NativeHandle<"hl_condition">):Void;

@:hlNative("std", "condition_timed_wait")
internal extern function nativeConditionTimedWait(condition:runtime.NativeHandle<"hl_condition">, timeout:Float):Bool;
#end

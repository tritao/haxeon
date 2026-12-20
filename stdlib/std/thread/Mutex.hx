package std.thread;

import runtime.NativeHandle;

#if wasm
/** A recursive lock on a Wasm module, which runs on one thread: there is no other thread to exclude, so taking it never waits. */
@:threadSafe
class Mutex {
	/** A lock no thread holds. */
	public function new() {}

	/** Takes the lock: at once, on one thread. */
	public function acquire():Void {}

	/** Takes the lock if no other thread holds it: always, on one thread. */
	public function tryAcquire():Bool
		return true;

	/** Gives back the lock once. */
	public function release():Void {}

	/** Runs `action` holding the lock: at once, on one thread. Its result. */
	public function with<T>(action:Void->T):T
		return action();
}
#else

/** A recursive lock: one thread holds it at a time, and the thread holding it may take it again. */
@:threadSafe
class Mutex {
	final handle:runtime.NativeHandle<"hl_mutex">;

	/** A lock no thread holds. */
	public function new()
		handle = nativeMutexAlloc(true);

	/** Takes the lock, waiting while another thread holds it. Each take needs its `release`. */
	public function acquire():Void
		nativeMutexAcquire(handle);

	/** Takes the lock if no other thread holds it: whether it did, without waiting. */
	public function tryAcquire():Bool
		return nativeMutexTryAcquire(handle);

	/** Gives back the lock once. */
	public function release():Void
		nativeMutexRelease(handle);

	/** Runs `action` holding the lock and gives the lock back however `action` ends: its result. */
	public function with<T>(action:Void->T):T {
		acquire();
		defer release();
		return action();
	}
}

@:hlNative("std", "mutex_alloc")
internal extern function nativeMutexAlloc(gcThread:Bool):runtime.NativeHandle<"hl_mutex">;

@:hlNative("std", "mutex_acquire")
internal extern function nativeMutexAcquire(mutex:runtime.NativeHandle<"hl_mutex">):Void;

@:hlNative("std", "mutex_try_acquire")
internal extern function nativeMutexTryAcquire(mutex:runtime.NativeHandle<"hl_mutex">):Bool;

@:hlNative("std", "mutex_release")
internal extern function nativeMutexRelease(mutex:runtime.NativeHandle<"hl_mutex">):Void;
#end

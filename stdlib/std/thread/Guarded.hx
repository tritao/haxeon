package std.thread;

/**
 * A value owned by a recursive lock: the guarded value is only reachable inside `with`, `withVoid`, or `tryWith` while
 * the lock is held, and `defer` ensures the lock is always released even if the callback throws.
 */
@:threadSafe
class Guarded<T> {
	final mutex = new Mutex();
	var value:T;

	/** Wraps `value` in a new lock so concurrent threads can only access it under exclusion. */
	public function new(value:T)
		this.value = value;

	/** Acquires the lock, passes the guarded value to `fn`, releases the lock, and returns `fn`'s result. */
	public function with<R>(fn:T->R):R {
		mutex.acquire();
		defer mutex.release();
		return fn(value);
	}

	/** Acquires the lock, passes the guarded value to `fn`, and releases the lock. */
	public function withVoid(fn:T->Void):Void {
		mutex.acquire();
		defer mutex.release();
		fn(value);
	}

	/**
	 * Attempts to acquire the lock without waiting; if acquired, invokes `fn` with the guarded value, releases the lock,
	 * and returns true. Otherwise returns false without invoking `fn`.
	 */
	public function tryWith(fn:T->Void):Bool {
		if (!mutex.tryAcquire())
			return false;
		defer mutex.release();
		fn(value);
		return true;
	}

	/** Replaces the guarded value under the lock and returns the previous value. */
	public function replace(next:T):T {
		mutex.acquire();
		defer mutex.release();
		var previous = value;
		value = next;
		return previous;
	}
}

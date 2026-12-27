package std.thread;

/**
 * A value owned by a condition variable and its recursive lock: the guarded value is only reachable inside `with` or
 * `withVoid` while the lock is held, with `wait`, `signal`, and `broadcast` on the passed `Condition`, and `defer`
 * ensures the lock is always released even if the callback throws.
 */
@:threadSafe
class Monitor<T> {
	final condition = Condition();
	var value:T;

	/** Wraps `value` in a new condition variable and lock so concurrent threads only access and wait on it under exclusion. */
	public function new(value:T)
		this.value = value;

	/** Acquires the lock, passes the guarded value and condition to `fn`, releases the lock, and returns `fn`'s result. */
	public function with<R>(fn:(T, Condition) -> R):R {
		condition.acquire();
		defer condition.release();
		return fn(value, condition);
	}

	/** Acquires the lock, passes the guarded value and condition to `fn`, and releases the lock. */
	public function withVoid(fn:(T, Condition) -> Void):Void {
		condition.acquire();
		defer condition.release();
		fn(value, condition);
	}
}

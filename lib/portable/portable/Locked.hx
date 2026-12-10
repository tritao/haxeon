package portable;

import sys.thread.Mutex;

/**
 * A mutex that owns the state it protects (ADR 0039): callers can only read or mutate `value` through `with` or `run` while
 * holding the lock, making unsynchronized access impossible by construction. Always releases the lock on exception.
 */
@:threadSafe
@:nullSafety(Strict)
class Locked<T> {
	final mutex = new Mutex();
	final value:T;

	/** Wraps `value` in a new lock. */
	public function new(value:T) {
		this.value = value;
	}

	/** Runs `fn` with exclusive access to the protected state and returns its result. */
	public inline function with<R>(fn:T->R):R {
		mutex.acquire();
		try {
			var result = fn(value);
			mutex.release();
			return result;
		} catch (error:haxe.Exception) {
			mutex.release();
			throw error;
		}
	}

	/** Runs `fn` with exclusive access to the protected state. */
	public inline function run(fn:T->Void):Void {
		mutex.acquire();
		try {
			fn(value);
			mutex.release();
		} catch (error:haxe.Exception) {
			mutex.release();
			throw error;
		}
	}
}

package std.thread;

import std.time.Duration;

#if wasm
/**
 * Permits on a Wasm module, which runs on one thread: `release` adds one and `acquire` takes one, which must already be
 * there, since no other thread can add it. `acquire` without one throws rather than hang; `tryAcquire` answers false.
 */
@:threadSafe
class Semaphore {
	var permits:Int;

	/** A semaphore holding `permits` permits. */
	public function new(permits:Int = 0) {
		if (permits < 0)
			throw new Exception("a semaphore cannot start with fewer than no permits");
		this.permits = permits;
	}

	/** Takes a permit, which must be there: throws when none is, as no other thread could add it. */
	public function acquire():Void {
		if (permits == 0)
			throw new Exception("an acquire with no permit would never end on one thread");
		permits--;
	}

	/** Takes a permit if one is there: whether it took one. A timeout changes nothing, on one thread. */
	public function tryAcquire(timeoutSeconds:Float = 0):Bool
		return tryAcquireWithin(Duration.fromTimeoutSeconds(timeoutSeconds));

	/** Takes a permit if one is there: whether it took one. A timeout changes nothing, on one thread. */
	public function tryAcquireWithin(timeout:Duration):Bool {
		if (permits == 0)
			return false;
		permits--;
		return true;
	}

	/** Adds a permit. */
	public function release():Void
		permits++;
}
#else

/**
 * Permits handed between threads: `release` adds one, and `acquire` takes one, waiting until there is one. A release
 * before the acquire counts as much as one after it.
 */
@:threadSafe
class Semaphore {
	final condition = new Condition();
	var permits:Int;

	/** A semaphore holding `permits` permits. */
	public function new(permits:Int = 0) {
		if (permits < 0)
			throw new Exception("a semaphore cannot start with fewer than no permits");
		this.permits = permits;
	}

	/** Takes a permit, waiting as long as it takes for one. */
	public function acquire():Void {
		condition.acquire();
		defer condition.release();
		while (permits == 0)
			condition.wait();
		permits--;
	}

	/**
	 * Takes a permit if one comes within `timeoutSeconds` (0 or negative: only one there already): whether it took one.
	 * Throws when `timeoutSeconds` is NaN.
	 */
	public function tryAcquire(timeoutSeconds:Float = 0):Bool {
		var timeout = Duration.fromTimeoutSeconds(timeoutSeconds);
		// A negative count has always meant no wait here, not a wait without limit.
		return tryAcquireWithin(timeout.isForever() ? Duration.zero() : timeout);
	}

	/**
	 * Takes a permit if one comes within `timeout` (`Duration.zero()`: only one there already; `Duration.forever()`: as
	 * long as it takes, as `acquire`): whether it took one.
	 */
	public function tryAcquireWithin(timeout:Duration):Bool {
		if (timeout.isForever()) {
			acquire();
			return true;
		}
		condition.acquire();
		defer condition.release();
		// The clock a wait is measured on must not move with the system's time.
		var deadline = monotonicTime() + timeout.inSeconds();
		while (permits == 0) {
			var remaining = deadline - monotonicTime();
			if (!(remaining > 0))
				return false;
			condition.wait(remaining);
		}
		permits--;
		return true;
	}

	/** Adds a permit, letting one waiter, present or future, through. */
	public function release():Void {
		condition.acquire();
		defer condition.release();
		permits++;
		condition.signal();
	}
}

@:hlNative("haxeon_runtime", "__sys_monotonic_time")
internal extern function monotonicTime():Float;
#end

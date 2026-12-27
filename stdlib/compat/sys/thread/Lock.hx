package sys.thread;

/** A counting lock, as in standard Haxe: each `release` lets one `wait` through, before or after it waits (`std.thread.Semaphore`). */
@:threadSafe
class Lock {
	final semaphore = new std.thread.Semaphore();

	/** A lock with no release to consume. */
	public function new() {}

	/**
		Waits for a release and consumes it. With a timeout in seconds, gives up
		after it and returns false; without one, waits as long as it takes.
	 **/
	public function wait(?timeout:Float):Bool {
		if (timeout != null)
			return semaphore.tryAcquire(timeout);
		semaphore.acquire();
		return true;
	}

	/** Lets one waiter, present or future, through. */
	public function release():Void
		semaphore.release();
}

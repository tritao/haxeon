package std.async;

/**
 * The event loop of a thread, as `std.async` sees it: something that runs what happened, and can wait for more. A library
 * with a loop of its own (NativeKit's `EventPump`) implements it and tells `AsyncLoop.install`, so the standard library
 * needs to know no such library.
 *
 * `schedule` may be called from any thread. It runs its task on the driver's thread, in a later `pumpOnce`, and ends a
 * `wait` in progress. The rest is called on the driver's thread.
 */
interface EventDriver extends Scheduler {
	/** Runs one thing that is ready, without waiting; false when nothing was. */
	function pumpOnce():Bool;

	/**
	 * Waits until something may be ready, for `timeoutSeconds` at most (`Math.POSITIVE_INFINITY` for no limit). It runs none
	 * of it, and may return early.
	 */
	function wait(timeoutSeconds:Float):Void;
}

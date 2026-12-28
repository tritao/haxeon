package std.async;

/** The side of a `Future` that settles it: its producer keeps the promise and hands out `future`. */
class Promise<T> {
	/** The future this promise settles. */
	public final future:Future<T>;

	/** A promise with a pending future. */
	public function new() future = Future<T>();

	/** Installs the producer's cancellation and observation hooks before publishing the future. */
	public function setControls(cancel:Null<Void->Void>, ?detach:Void->Void):Void {
		if (!future.isComplete()) future.setControls(cancel, detach);
	}

	/** Settles the future with `outcome`. Does nothing once it has settled. */
	public function resolve(outcome:Outcome<T>):Void {
		if (outcome == null) throw Exception("Promise outcome cannot be null");
		future.finish(outcome);
	}

	/** Settles the future with the value `value`. Does nothing once it has settled. */
	public function complete(value:T):Void future.finish(Success(value));

	/**
	 * Settles the future as failed with `error`, which each `await` of it throws. Does nothing once it has settled. Where
	 * nothing observes the future yet, and no `Supervisor` or `EventDriver` of the thread can report that, throws `error`.
	 */
	public function fail(error:Exception):Void {
		if (error == null) throw Exception("Promise error cannot be null");
		future.finish(Failed(error));
	}

	/** Settles the future as cancelled. Does nothing once it has settled. */
	public function cancel():Void future.finish(Cancelled);
}

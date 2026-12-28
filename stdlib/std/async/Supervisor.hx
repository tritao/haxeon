package std.async;

import std.thread.ThreadLocal;

/**
 * Takes what one piece of asynchronous work throws, wherever that happens, so that it ends that work and not the event loop.
 *
 * What an async function throws fails its future, and so reaches the function that awaits it. What is left is a future that
 * nobody observes, and a callback of `Future.onComplete` that throws into the poll or tick that settles the future. `run`
 * takes those as well: a server uses it to answer the one request whose handler has a bug, and goes on with the others.
 */
class Supervisor {
	static final perThread = ThreadLocal<Supervisor>();

	/** Whether any thread ever ran supervised work: until then `Future.onComplete` has nothing to look for. */
	internal static var used = false;

	/** The failures of the work's futures that nothing has observed yet. */
	internal final unobserved:Array<UnobservedFailure> = [];

	/** How many calls of `within` are in progress. */
	var depth = 0;

	private function new(@:escaping final failed:(Exception) -> Void) {}

	/**
	 * Calls `work`, and gives `failed` each exception that nothing in it handles: the one its future fails with, one thrown by
	 * a callback that it registered on a pending future, and that of a future it started which nothing observed by the end of
	 * the turn that it failed in. What `failed` throws goes to whoever settled the future.
	 *
	 * The future settles as the work's does, or as `Cancelled` once `failed` was called. Cancelling it cancels the work.
	 */
	public static function run<T>(work:() -> Future<T>, escaping failed:(Exception) -> Void):Future<T> {
		used = true;
		final promise = Promise<T>();
		var started:Null<Future<T>> = null;
		final fail = (error:Exception) -> {
			defer promise.cancel();
			failed(error);
		};
		Supervisor(fail).within(() -> {
			final made = work();
			_ = made.observe();
			started = made;
		});
		final running = started;
		if (running == null)
			return promise.future;
		promise.setControls(() -> {
			if (!running.cancel())
				promise.cancel();
		});
		running.onComplete(outcome -> switch outcome {
			case Failed(error): fail(error);
			case Success(_), Cancelled, Stopped: promise.resolve(outcome);
		});
		return promise.future;
	}

	/** The supervisor of the work that this thread is running, or null. */
	internal static function current():Null<Supervisor>
		return perThread.value;

	/** `callback`, supervised as the code that registers it is. */
	internal static function keep<T>(escaping callback:(Outcome<T>) -> Void):(Outcome<T>) -> Void {
		final supervisor = perThread.value;
		return supervisor == null ? callback : outcome -> supervisor.within(() -> callback(outcome));
	}

	function within(action:() -> Void):Void {
		final outer = perThread.value;
		var thrown:Null<Exception> = null;
		perThread.value = this;
		depth++;
		try action() catch (error:Exception) {
			thrown = error;
		}
		depth--;
		perThread.value = outer;
		if (thrown != null)
			failed(thrown);
		// What a callback within another started is observed, if at all, by the time that the outer one ends.
		while (depth == 0 && unobserved.length > 0) {
			final failure = unobserved.shift();
			if (failure != null && !failure.settled) {
				failure.settled = true;
				failed(failure.error);
			}
		}
	}
}

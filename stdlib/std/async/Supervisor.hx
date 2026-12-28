package std.async;

import std.thread.ThreadLocal;

/**
 * Takes what one piece of asynchronous work throws, wherever that happens, so that it ends that work and not the event loop.
 *
 * An async function that throws after it waited throws into the poll or tick that resumed it, and its future never settles.
 * `run` catches that: a server uses it to answer the one request whose handler has a bug, and goes on with the others.
 */
class Supervisor {
	static final perThread = ThreadLocal<Supervisor>();

	/** Whether any thread ever ran supervised work: until then `Future.onComplete` has nothing to look for. */
	internal static var used = false;

	private function new(@:escaping final failed:(Exception) -> Void) {}

	/**
	 * Calls `work`, and gives `failed` each exception that it throws: now, or in a callback that it registered on a pending
	 * future, as each `await` does, and so on for those that the callback registers. What `failed` throws goes to whoever
	 * settled the future.
	 *
	 * The future settles as the work's does, or as `Cancelled` once `failed` was called. Cancelling it cancels the work.
	 */
	public static function run<T>(work:() -> Future<T>, escaping failed:(Exception) -> Void):Future<T> {
		used = true;
		final promise = Promise<T>();
		var started:Null<Future<T>> = null;
		Supervisor(error -> {
			defer promise.cancel();
			failed(error);
		}).within(() -> started = work());
		final running = started;
		if (running == null)
			return promise.future;
		promise.setControls(() -> {
			if (!running.cancel())
				promise.cancel();
		});
		running.onComplete(outcome -> promise.resolve(outcome));
		return promise.future;
	}

	/** `callback`, supervised as the code that registers it is. */
	internal static function keep<T>(escaping callback:(Outcome<T>) -> Void):(Outcome<T>) -> Void {
		final supervisor = perThread.value;
		return supervisor == null ? callback : outcome -> supervisor.within(() -> callback(outcome));
	}

	function within(action:() -> Void):Void {
		final outer = perThread.value;
		var thrown:Null<Exception> = null;
		perThread.value = this;
		try action() catch (error:Exception) {
			thrown = error;
		}
		perThread.value = outer;
		if (thrown != null)
			failed(thrown);
	}
}

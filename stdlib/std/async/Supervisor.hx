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
	static final perThread = ThreadLocal<SupervisorSlot>();

	/** Whether any thread ever ran supervised work: until then `Future.onComplete` has nothing to look for. */
	internal static var used = false;

	/** The failures of the work's futures that nothing has observed yet. */
	internal final unobserved:Array<UnobservedFailure> = [];

	/** How many calls of `within` are in progress. */
	var depth = 0;

	/** Whether a callback or an async function kept this, to go on as part of the work later. */
	var kept = false;

	private function new(@:escaping final failed:(Exception) -> Void) {}

	/** Gives what the work threw to whoever takes it. */
	function fail(error:Exception):Void failed(error);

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

	/**
	 * A function that calls `work` with what it is given, supervised as `run` does, for work that is started many times: a call
	 * whose future has settled by the time that `work` returns, with nothing left to go on or to report, allocates nothing.
	 *
	 * `failed` is given the argument with each exception, or with null when the work's future was cancelled or stopped.
	 */
	public static function each<A>(escaping work:(A) -> Future<Void>,
			escaping failed:(A, Null<Exception>) -> Void):(A) -> Void {
		used = true;
		// Used again once a call left nothing behind that has it.
		var spare:Null<CallSupervisor<A>> = null;
		return argument -> {
			final supervisor = spare ?? CallSupervisor<A>(work, failed);
			spare = null;
			if (supervisor.call(argument)) spare = supervisor;
		};
	}

	/** The supervisor of the work that this thread is running, or null, for what keeps it. */
	internal static function current():Null<Supervisor> {
		final supervisor = perThread.value?.active;
		if (supervisor != null) supervisor.kept = true;
		return supervisor;
	}

	/** `callback`, supervised as the code that registers it is. */
	internal static function keep<T>(escaping callback:(Outcome<T>) -> Void):(Outcome<T>) -> Void {
		final supervisor = current();
		return supervisor == null ? callback : outcome -> supervisor.within(() -> callback(outcome));
	}

	function within(action:() -> Void):Void {
		final outer = begin();
		var thrown:Null<Exception> = null;
		try action() catch (error:Exception) {
			thrown = error;
		}
		end(outer, thrown);
	}

	static function threadSlot():SupervisorSlot {
		var slot = perThread.value;
		if (slot == null) {
			slot = SupervisorSlot();
			perThread.value = slot;
		}
		return slot;
	}

	/** This thread's work is supervised by this until `end`, which takes what this answers. */
	internal function begin():Null<Supervisor> {
		final slot = threadSlot();
		final outer = slot.active;
		slot.active = this;
		depth++;
		return outer;
	}

	/** Ends what `begin` began, answering `outer`, where the work threw `thrown`, if anything. */
	internal function end(outer:Null<Supervisor>, thrown:Null<Exception>):Void {
		depth--;
		threadSlot().active = outer;
		if (thrown != null)
			fail(thrown);
		// What a callback within another started is observed, if at all, by the time that the outer one ends.
		while (depth == 0 && unobserved.length > 0) {
			final failure = unobserved.shift();
			if (failure != null && !failure.settled) {
				failure.settled = true;
				fail(failure.error);
			}
		}
	}
}

/** Supervises the calls of `Supervisor.each`, one after the other. */
private class CallSupervisor<A> extends Supervisor {
	/** What the call in progress, or the last one that something is left of, was given. */
	var argument:Null<A> = null;

	/** What `work` threw in the call in progress. */
	var thrown:Null<Exception> = null;

	public function new(@:escaping final work:(A) -> Future<Void>,
			@:escaping final callFailed:(A, Null<Exception>) -> Void)
		super(_ -> {});

	override function fail(error:Exception):Void callFailed(cast argument, error);

	/** Calls `work` with `given`, and answers whether nothing is left of the call, so that this can supervise another. */
	public function call(given:A):Bool {
		argument = given;
		final outer = begin(), running = start(given), error = thrown;
		thrown = null;
		end(outer, error);
		if (running == null) return false;
		if (!running.outcome.match(Success(_))) {
			running.onComplete(outcome -> switch outcome {
				case Success(_):
				case Failed(error): callFailed(given, error);
				case Cancelled, Stopped: callFailed(given, null);
			});
			return false;
		}
		if (kept) return false;
		argument = null;
		return true;
	}

	/** The future of `work`, or null when it threw. It is answered from within the `try`: a local that leaves one is boxed. */
	function start(given:A):Null<Future<Void>> {
		try {
			final made = work(given);
			_ = made.observe();
			return made;
		} catch (error:Exception) {
			thrown = error;
			return null;
		}
	}
}

/** Keep the thread's GC root between calls. Only the active scope holds a supervisor. */
private class SupervisorSlot {
	public var active:Null<Supervisor> = null;

	public function new() {}
}

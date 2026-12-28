package std.async;

/**
 * An async function that waits: its future, what the future that it awaits resumes, and what it keeps between, in one object.
 *
 * The compiler makes one for each call of a function that contains an `await` (docs/reference/ASYNC.md, "What a call
 * allocates"): a subclass whose `step` is the function's body, as a `switch` over `state`, and whose fields are its locals and
 * what it captures. A program has no use for it.
 */
abstract class AsyncTask<T> extends Future<T> {
	/** What the body waits for. */
	var awaited:Null<FutureState> = null;

	/** The supervisor of the code that waits. */
	var supervisor:Null<Supervisor> = null;

	/** The `defer` blocks and `scoped var`s of the body still to run, the last one first. */
	var cleanups:Null<Array<() -> Void>> = null;

	// Never called: the compiler makes the object where the function is called, its fields zero.
	private function new() super();

	/** Runs the body, of which `task` is this object, until it ends, and answers its outcome; or until it waits, and answers null. */
	public abstract function step(task:FutureState):Null<Outcome<T>>;

	/** Runs the body from its start until it ends or first waits. Its future is this. */
	public function start():Future<T> {
		final ended = step(this);
		// Once the body waits, another thread may be running it.
		if (ended != null) {
			outcome = ended;
			switch ended {
				case Failed(error): unobserved = UnobservedFailure.watch(error);
				case Success(_), Cancelled, Stopped:
			}
		}
		return this;
	}

	public override function waitsFor(future:FutureState):Bool {
		supervisor = Supervisor.used ? Supervisor.current() : null;
		awaited = future;
		if (future.attach(this)) return true;
		awaited = null;
		return false;
	}

	internal override function resume():Void {
		final supervisor = supervisor;
		if (supervisor == null) {
			advance();
			return;
		}
		final outer = supervisor.begin();
		var thrown:Null<Exception> = null;
		try advance() catch (error:Exception) {
			thrown = error;
		}
		supervisor.end(outer, thrown);
	}

	function advance():Void {
		awaited = null;
		final ended = step(this);
		// Settled out here, where what an observer throws is not the body's to catch.
		if (ended != null) finish(ended);
	}

	override function cancellable():Bool return true;

	override function requestCancellation():Void {
		cancelled = true;
		final child = awaited;
		awaited = null;
		if (child != null) _ = child.cancel();
	}

	public override function defers(escaping cleanup:() -> Void):Void {
		final list = cleanups;
		if (list == null) cleanups = [cleanup];
		else list.push(cleanup);
	}

	public override function depth():Int return cleanups?.length ?? 0;

	public override function unwind(kept:Int, suppress:Bool):Void {
		final list = cleanups;
		if (list == null) return;
		var thrown:Null<Exception> = null;
		while (list.length > kept) {
			final cleanup = list.pop();
			if (cleanup != null)
				try cleanup() catch (error:Exception) {
					if (thrown == null) thrown = error;
				}
		}
		if (thrown != null && !suppress) UnobservedFailure.rethrow(thrown);
	}
}

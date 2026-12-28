package std.async;

import std.thread.CancellationToken;

/**
 * Structured concurrency scope owning a group of child `Future`s and a cooperative `CancellationSource`.
 *
 * Cancelling the scope cancels its `CancellationToken` and requests cancellation on every currently active tracked
 * child future. Any future tracked after cancellation is cancelled immediately.
 */
class AsyncScope {
	final source = CancellationSource();
	final parent:Null<CancellationToken>;
	final active:Array<TrackedChild> = [];
	final waiters:Array<Promise<Void>> = [];
	var nextId = 0;

	/**
	 * Creates a new scope, optionally linked to a `parent` cancellation token.
	 * If `parent` is already cancelled, the scope starts cancelled immediately.
	 */
	public function new(?parent:CancellationToken) {
		this.parent = parent;
		if (parent != null && parent.isCancelled())
			source.cancel();
	}

	/** Returns the read-only `CancellationToken` owned by this scope. */
	public function token():CancellationToken {
		if (parent != null && parent.isCancelled())
			source.cancel();
		return source.token();
	}

	/** Returns `true` if this scope or its `parent` token has been cancelled. */
	public function isCancelled():Bool
		return source.isCancelled() || (parent != null && parent.isCancelled());

	/**
	 * Cancels this scope's `CancellationSource` and calls `cancel()` on every currently active tracked child future.
	 */
	public function cancel():Void {
		source.cancel();
		if (active.length == 0)
			return;
		final snapshot = active.copy();
		for (child in snapshot)
			child.cancelFn();
	}

	/**
	 * Tracks `future` while it remains pending and removes it automatically once it settles.
	 * If the scope is already cancelled, calls `future.cancel()` immediately and does not retain it.
	 */
	public function track<T>(future:Future<T>):Future<T> {
		if (future.isComplete())
			return future;
		if (isCancelled()) {
			source.cancel();
			future.cancel();
			return future;
		}
		final id = nextId++;
		active.push(TrackedChild(id, () -> {
			future.cancel();
		}));
		future.whenSettled(_ -> removeChild(id));
		return future;
	}

	/**
	 * Starts an asynchronous task `work` under this scope, passing the scope's `CancellationToken` and tracking the
	 * returned `Future<T>`.
	 *
	 * If the scope is already cancelled, returns `Future.cancelled()` without invoking `work`.
	 */
	public function spawn<T>(work:CancellationToken->Future<T>):Future<T> {
		if (isCancelled()) {
			source.cancel();
			return Future.cancelled();
		}
		return track(work(token()));
	}

	/**
	 * Schedules `work` on `scheduler` under this scope, tracking the returned `Future<T>`.
	 *
	 * If the scope is already cancelled before `work` runs, the future settles as `Cancelled` without invoking `work`.
	 * It settles as `Failed` with what `work` throws.
	 */
	public function launch<T>(scheduler:Scheduler, escaping work:CancellationToken->T):Future<T> {
		if (isCancelled()) {
			source.cancel();
			return Future.cancelled();
		}
		final promise = Promise<T>();
		promise.setControls(() -> promise.cancel());
		final future = track(promise.future);
		final scopeToken = token();
		scheduler.schedule(() -> {
			if (promise.future.isComplete() || isCancelled()) {
				source.cancel();
				promise.cancel();
				return;
			}
			var result:T;
			try {
				result = work(scopeToken);
			} catch (error:Exception) {
				promise.fail(error);
				return;
			}
			if (!promise.future.isComplete()) {
				if (isCancelled()) {
					source.cancel();
					promise.cancel();
				} else {
					promise.complete(result);
				}
			}
		});
		return future;
	}

	/**
	 * Returns a `Future<Void>` that settles once all currently active tracked children have settled,
	 * or settles immediately if `activeCount() == 0`.
	 */
	public function awaitAll():Future<Void> {
		if (active.length == 0)
			return Future.resolvedVoid();
		final promise = Promise<Void>();
		waiters.push(promise);
		return promise.future;
	}

	/** Returns the number of tracked child futures that are still pending. */
	public function activeCount():Int
		return active.length;

	function removeChild(id:Int):Void {
		for (i in 0...active.length) {
			if (active[i].id == id) {
				active.splice(i, 1);
				break;
			}
		}
		if (active.length == 0 && waiters.length > 0) {
			final ready = waiters.copy();
			waiters.truncate(0);
			for (waiter in ready)
				waiter.complete();
		}
	}
}

private class TrackedChild {
	public final cancelFn:Void->Void;

	public function new(public final id:Int, escaping cancelFn:Void->Void) {
		this.cancelFn = cancelFn;
	}
}

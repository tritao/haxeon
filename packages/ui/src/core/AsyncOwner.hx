package haxeon.ui.core;

import std.async.AsyncScope;
import std.async.Future;
import std.async.Outcome;
import std.reactive.ReactiveRuntime;
import std.thread.CancellationToken;

/**
 * Lifecycle owner bridging UI disposal (`Stateful` mount teardown or controller cleanup) with `std.async.AsyncScope`
 * and reactive `Effect`-scoped async workflows.
 *
 * Disposing an `AsyncOwner` disposes every owned `Disposable` in reverse order and cancels every tracked in-flight
 * `Future` via its underlying `AsyncScope`.
 */
class AsyncOwner implements Disposable {
	final scope:AsyncScope;
	var owned:Null<Array<Disposable>> = null;

	/** Whether `dispose` has been called on this owner. */
	public private(set) var disposed:Bool = false;

	/** Creates a new async lifecycle owner, optionally linked to a `parent` cancellation token. */
	public function new(?parent:CancellationToken) {
		scope = AsyncScope(parent);
	}

	/** Returns the read-only `CancellationToken` cancelled when this owner disposes. */
	public function token():CancellationToken
		return scope.token();

	/** Returns the number of tracked in-flight futures still pending directly on this owner. */
	public function activeCount():Int
		return scope.activeCount();

	/**
	 * Registers `resource` to be disposed when this owner disposes, and returns it.
	 * If this owner is already disposed, disposes `resource` immediately.
	 */
	public function own<D:Disposable>(resource:D):D {
		if (resource == null) throw Exception("AsyncOwner.own requires a Disposable");
		if (disposed) {
			resource.dispose();
			return resource;
		}
		var list = owned;
		if (list == null) {
			list = [];
			owned = list;
		}
		list.push(resource);
		return resource;
	}

	/**
	 * Launches an asynchronous workflow tied to this owner's `AsyncScope`.
	 *
	 * If the owner is already disposed, returns `Future.cancelled()` without invoking `work`.
	 * When `onComplete` is supplied, it runs outside reactive tracking only if this owner is still live when the
	 * future settles (including inline on the synchronous fast path for already-resolved futures).
	 */
	public function spawn<T>(work:(CancellationToken) -> Future<T>, ?onComplete:(Outcome<T>) -> Void):Future<T> {
		if (work == null) throw Exception("AsyncOwner.spawn requires work");
		if (disposed || scope.isCancelled()) return Future.cancelled();
		final future = work(scope.token());
		final settled = future.outcome;
		if (settled != null) {
			if (!disposed && onComplete != null) {
				_ = future.observe();
				final handler:(Outcome<T>) -> Void = onComplete;
				ReactiveRuntime.withoutTracking1(handler, settled);
			}
			return future;
		}
		if (disposed) {
			future.cancel();
			return future;
		}
		scope.track(future);
		if (onComplete != null) {
			final handler:(Outcome<T>) -> Void = onComplete;
			future.onComplete(outcome -> {
				if (disposed) return;
				ReactiveRuntime.withoutTracking1(handler, outcome);
			});
		}
		return future;
	}

	/** Creates an imperative `AsyncTask<T>` owned by this owner and linked to its cancellation token. */
	public function task<T>():AsyncTask<T>
		return own(AsyncTask<T>(token()));

	/**
	 * Creates a reactive `AsyncResource<T>` owned by this owner. Whenever tracked `Signal` or `Observable` reads
	 * inside `work` change, the previous in-flight future is cancelled before the next run starts.
	 */
	public function resource<T>(escaping work:(CancellationToken) -> Future<T>):AsyncResource<T>
		return own(AsyncResource<T>(work, token()));

	/**
	 * Creates a reactive `AsyncResource<T>` owned by this owner that tracks dependencies in `read` and runs `work`
	 * outside reactive tracking.
	 */
	public function watch<I, T>(escaping read:() -> I,
			escaping work:(I, CancellationToken) -> Future<T>):AsyncResource<T>
		return own(AsyncResource.watch(read, work, token()));

	/**
	 * Runs an `Effect`-scoped `Future<Void>` workflow owned by this owner, tracking dependencies in `read` and running
	 * `work` outside reactive tracking so it may freely update `Signal` or `Observable` state.
	 */
	public function effect<I>(escaping read:() -> I,
			escaping work:(I, CancellationToken) -> Future<Void>):AsyncResource<Void>
		return own(AsyncResource.watch(read, work, token()));

	/** Disposes all owned resources in reverse order and cancels every in-flight future on this owner. */
	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		var failure:Null<Exception> = null;
		final list = owned;
		owned = null;
		if (list != null) {
			var index = list.length;
			while (index > 0) {
				index--;
				try list[index].dispose() catch (error:Exception) {
					if (failure == null) failure = error;
				}
			}
		}
		try ReactiveRuntime.withoutTracking(() -> scope.cancel()) catch (error:Exception) {
			if (failure == null) failure = error;
		}
		if (failure != null) throw failure;
	}
}

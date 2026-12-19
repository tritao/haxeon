package haxeon.ui.core;

import std.async.Future;
import std.reactive.Effect;
import std.reactive.ReactiveRuntime;
import std.reactive.Signal;
import std.thread.CancellationToken;

/**
 * Reactive `Effect`-driven asynchronous resource.
 *
 * Whenever a `Signal` or `Observable` read while starting the resource changes and effects flush, the previous
 * in-flight `AsyncScope` is cancelled before the next run starts, and stale results are never applied.
 */
class AsyncResource<T> implements Disposable {
	final task:AsyncTask<T>;
	final work:CancellationToken->Future<T>;
	final effect:Effect;

	/** Reactive lifecycle state of the latest run. */
	public var state(get, never):Signal<AsyncState<T>>;

	inline function get_state():Signal<AsyncState<T>>
		return task.state;

	/** Whether a run is currently in flight. Reading tracks `state`. */
	public var loading(get, never):Bool;

	inline function get_loading():Bool
		return task.loading;

	/** The latest `Ready` value, or `null` when idle, loading, cancelled, or stopped. Reading tracks `state`. */
	public var value(get, never):Null<T>;

	inline function get_value():Null<T>
		return task.value;

	/** Whether `dispose` has been called on this resource. */
	public var disposed(get, never):Bool;

	inline function get_disposed():Bool
		return task.disposed;

	/**
	 * Creates a reactive async resource that runs `work` immediately and again whenever any `Signal` or `Observable`
	 * field read synchronously by `work` changes.
	 */
	public function new(@:escaping work:CancellationToken->Future<T>, ?parent:CancellationToken) {
		if (work == null) throw new Exception("AsyncResource requires work");
		this.work = work;
		task = new AsyncTask<T>(parent);
		effect = new Effect(() -> {
			task.start(this.work);
		});
	}

	/**
	 * Creates a reactive async resource that tracks dependencies in `read` and runs `work` outside reactive tracking.
	 *
	 * Separating `read` and `work` lets `work` freely mutate `Signal` or `Observable` state even when its `await`s
	 * complete on the synchronous fast path.
	 */
	public static function watch<I, T>(@:escaping read:Void->I,
			@:escaping work:(I, CancellationToken) -> Future<T>, ?parent:CancellationToken):AsyncResource<T> {
		if (read == null || work == null)
			throw new Exception("AsyncResource.watch requires read and work callbacks");
		return new AsyncResource<T>(token -> {
			final input = read();
			return ReactiveRuntime.withoutTracking(() -> work(input, token));
		}, parent);
	}

	/** Re-runs the resource immediately, cancelling any in-flight run and refreshing tracked dependencies. */
	public function reload():Void {
		if (!task.disposed) effect.retrack();
	}

	/** Cancels the currently in-flight run without disposing the reactive effect. */
	public function cancel():Void
		task.cancel();

	/** Disposes the reactive effect and cancels any in-flight run. */
	public function dispose():Void {
		effect.dispose();
		task.dispose();
	}
}

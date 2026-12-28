package haxeon.ui.core;

import std.async.AsyncScope;
import std.async.Future;
import std.async.Outcome;
import std.reactive.ReactiveRuntime;
import std.reactive.Signal;
import std.thread.CancellationToken;

/**
 * Imperative, latest-wins asynchronous task slot backed by `std.async.AsyncScope` and reactive `Signal` state.
 *
 * Starting a new run cancels the previous in-flight `AsyncScope` and ignores any stale completion from earlier runs.
 * Already-settled futures complete inline on the synchronous fast path without pulsing `Loading` or allocating a
 * completion callback.
 */
class AsyncTask<T> implements Disposable {
	/** Reactive lifecycle state of the latest run. */
	public final state:Signal<AsyncState<T>> = Signal<AsyncState<T>>(Idle);

	final parent:Null<CancellationToken>;
	var currentScope:Null<AsyncScope> = null;
	var generation:Int = 0;

	/** Whether `dispose` has been called on this task. */
	public private(set) var disposed:Bool = false;

	/** Creates a new idle async task, optionally linked to a `parent` cancellation token. */
	public function new(?parent:CancellationToken) {
		this.parent = parent;
	}

	/** Whether a run is currently in flight. Reading tracks `state`. */
	public var loading:Bool {
		get return state.value.match(Loading);
	}

	/** The latest `Ready` value, or `null` when idle, loading, failed, cancelled, or stopped. Reading tracks `state`. */
	public var value:Null<T> {
		get {
			return switch state.value {
				case Ready(current): current;
				case Idle | Loading | Failed(_) | Cancelled | Stopped: null;
			};
		}
	}

	/**
	 * Cancels any previous in-flight run and starts `work` under a fresh `AsyncScope`.
	 *
	 * If this task is disposed or its `parent` token is already cancelled, returns `Future.cancelled()` without
	 * invoking `work`.
	 */
	public function start(work:(CancellationToken) -> Future<T>):Future<T> {
		if (work == null) throw Exception("AsyncTask.start requires work");
		if (disposed || (parent != null && parent.isCancelled())) {
			generation++;
			cancelCurrent();
			return Future.cancelled();
		}
		cancelCurrent();
		final runId = ++generation;
		final scope = AsyncScope(parent);
		currentScope = scope;
		var future:Future<T>;
		try {
			future = work(scope.token());
		} catch (error:Exception) {
			if (currentScope == scope) currentScope = null;
			ReactiveRuntime.withoutTracking(() -> scope.cancel());
			throw error;
		}
		if (disposed || runId != generation) {
			if (currentScope == scope) currentScope = null;
			if (!future.isComplete()) future.cancel();
			return future;
		}
		final settled = future.outcome;
		if (settled != null) {
			if (currentScope == scope) currentScope = null;
			applyOutcome(settled);
			return future;
		}
		writeState(Loading);
		scope.track(future);
		// The state shows a failure, but it is still the program's to handle.
		future.whenSettled(outcome -> {
			if (disposed || runId != generation) return;
			if (currentScope == scope) currentScope = null;
			applyOutcome(outcome);
		});
		return future;
	}

	/** Cancels the currently in-flight run, if any, and marks `state` as `Cancelled`. */
	public function cancel():Void {
		generation++;
		final hadInFlight = currentScope != null;
		cancelCurrent();
		if (hadInFlight && !disposed) writeState(Cancelled);
	}

	/** Cancels any in-flight run and resets `state` back to `Idle`. */
	public function reset():Void {
		generation++;
		cancelCurrent();
		if (!disposed) writeState(Idle);
	}

	/** Permanently stops this task, cancels any in-flight run, and ignores late settlements. */
	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		generation++;
		cancelCurrent();
	}

	function cancelCurrent():Void {
		final previous = currentScope;
		if (previous == null) return;
		currentScope = null;
		ReactiveRuntime.withoutTracking(() -> previous.cancel());
	}

	function applyOutcome(outcome:Outcome<T>):Void {
		final next:AsyncState<T> = switch outcome {
			case Success(resolved): Ready(resolved);
			case Failed(error): Failed(error);
			case Cancelled: Cancelled;
			case Stopped: Stopped;
		};
		writeState(next);
	}

	function writeState(next:AsyncState<T>):Void {
		ReactiveRuntime.withoutTracking(() -> {
			state.value = next;
		});
	}
}

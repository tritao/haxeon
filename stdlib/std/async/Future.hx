package std.async;

import std.thread.CancellationToken;
#if !wasm
import std.thread.Mutex;
import std.thread.Thread;
#end

/**
 * One-shot completion owned by a single thread. There is no background scheduler.
 * Producers deliver completion on the owner's poll or tick and must post there
 * first if work finishes elsewhere (`offThread` does, given the owner's `Scheduler`).
 * Callbacks run on the owner, immediately if already settled.
 */
class Future<T> extends FutureState {
	/**
	 * The future every `resolvedVoid` answers. Nothing about a future that succeeded changes again, whoever holds it, so one is
	 * enough.
	 */
	public static final COMPLETED_VOID:Future<Void> = settledAs(Success());

	static final COMPLETED_TRUE:Future<Bool> = settledAs(Success(true));
	static final COMPLETED_FALSE:Future<Bool> = settledAs(Success(false));

	var cancellation:Null<Void->Void>;
	var detach:Null<Void->Void>;
	/** The async function that waits for the outcome, when it was the first to: no callback is made for it. */
	var waiter:Null<FutureState> = null;
	/** The callback registered first, when no async function waited before. */
	var callback:Null<Outcome<T>->Void> = null;
	/** What was registered after `waiter` or `callback`, in order. */
	var callbacks:Null<Array<Outcome<T>->Void>> = null;
	#if !wasm
	/** Orders `onComplete` with `finish` when another thread settles the future itself (`offThread`, `Timers`). */
	@:allow(std.async.Timers)
	var guard:Null<Mutex> = null;
	#end
	/** The failure the future settled with while nothing observed it. */
	var unobserved:Null<UnobservedFailure> = null;
	/**
	 * The settled outcome once complete, or `null` while pending. Reading it leaves a failure unobserved; `observe` does not.
	 */
	public private(set) var outcome:Null<Outcome<T>>;

	@:allow(std.async.Promise)
	private function new() {}

	static function settledAs<T>(outcome:Outcome<T>):Future<T> {
		final future = Future<T>();
		future.outcome = outcome;
		return future;
	}

	/** Returns an already-settled `Future<T>` with `Success(value)`, without allocating a `Promise`. */
	public static function resolved<T>(value:T):Future<T> return settledAs(Success(value));

	/** Returns `COMPLETED_VOID`, the future already settled with `Success()`: nothing is allocated. */
	public static function resolvedVoid():Future<Void> return COMPLETED_VOID;

	/** Returns the future already settled with `Success(value)` that every such call shares: nothing is allocated. */
	public static function resolvedBool(value:Bool):Future<Bool> return value ? COMPLETED_TRUE : COMPLETED_FALSE;

	/** Returns an already-settled `Future<T>` with `outcome`, without allocating a `Promise`. */
	public static function fromOutcome<T>(outcome:Outcome<T>):Future<T> {
		if (outcome == null) throw Exception("Future outcome cannot be null");
		final future = Future<T>();
		future.outcome = outcome;
		switch outcome {
			case Failed(error): future.unobserved = UnobservedFailure.watch(error);
			case Success(_), Cancelled, Stopped:
		}
		return future;
	}

	/**
	 * Returns an already-settled `Future<T>` with `Failed(error)`, without allocating a `Promise`: what an async function
	 * that throws before it waits answers.
	 */
	public static function failed<T>(error:Exception):Future<T> {
		if (error == null) throw Exception("Future error cannot be null");
		return fromOutcome(Failed(error));
	}

	/** Returns an already-settled `Future<T>` with `Cancelled`, without allocating a `Promise`. */
	public static function cancelled<T>():Future<T> return settledAs(Cancelled);

	/** Returns an already-settled `Future<T>` with `Stopped`, without allocating a `Promise`. */
	public static function stopped<T>():Future<T> return settledAs(Stopped);

	/**
	 * Settles with every future's value in input order once all succeed, or immediately with the first
	 * non-success outcome (`Failed`, `Cancelled` or `Stopped`). An empty array settles immediately with `[]`.
	 */
	public static function all<T>(futures:Array<Future<T>>):Future<Array<T>> {
		final count = futures.length;
		if (count == 0)
			return resolved([]);
		final promise = Promise<Array<T>>();
		final results:Array<Null<T>> = [];
		for (_ in 0...count)
			results.push(null);
		var remaining = count;
		var settled = false;
		promise.setControls(() -> {
			for (future in futures)
				future.cancel();
		});
		// Each is observed, also once the result is known: a later failure has no report of its own.
		for (i in 0...count) {
			final index = i;
			futures[index].onComplete(outcome -> {
				if (settled || promise.future.isComplete())
					return;
				switch outcome {
					case Success(value):
						results[index] = value;
						remaining--;
						if (remaining == 0) {
							settled = true;
							final ordered:Array<T> = [];
							for (item in results)
								ordered.push(cast item);
							promise.complete(ordered);
						}
					case Failed(error):
						settled = true;
						promise.fail(error);
					case Cancelled:
						settled = true;
						promise.resolve(Cancelled);
					case Stopped:
						settled = true;
						promise.resolve(Stopped);
				}
			});
		}
		return promise.future;
	}

	/**
	 * Settles with the first outcome (`Success`, `Failed`, `Cancelled`, or `Stopped`) among `futures`, ignoring later
	 * settlements, failures too. An empty array remains pending.
	 */
	public static function race<T>(futures:Array<Future<T>>):Future<T> {
		final promise = Promise<T>();
		promise.setControls(() -> {
			for (future in futures)
				future.cancel();
		});
		for (future in futures)
			future.onComplete(outcome -> promise.resolve(outcome));
		return promise.future;
	}

	/**
	 * Settles with the first `Success` among `futures`, ignoring earlier `Failed`, `Cancelled` or `Stopped` outcomes.
	 * When every future settles without succeeding, settles with the first failure, or as `Cancelled` if none failed (or
	 * `Stopped` if every future settled as `Stopped`). When `futures` is empty, settles as `Cancelled`.
	 */
	public static function any<T>(futures:Array<Future<T>>):Future<T> {
		final count = futures.length;
		if (count == 0)
			return cancelled();
		final promise = Promise<T>();
		var remaining = count;
		var sawCancelled = false;
		var failure:Null<Exception> = null;
		final settleLast = () -> {
			remaining--;
			if (remaining > 0)
				return;
			final error = failure;
			if (error != null)
				promise.fail(error);
			else
				promise.resolve(sawCancelled ? Cancelled : Stopped);
		};
		promise.setControls(() -> {
			for (future in futures)
				future.cancel();
		});
		for (future in futures) {
			future.onComplete(outcome -> {
				if (promise.future.isComplete())
					return;
				switch outcome {
					case Success(value):
						promise.complete(value);
					case Cancelled:
						sawCancelled = true;
						settleLast();
					case Stopped:
						settleLast();
					case Failed(error):
						if (failure == null)
							failure = error;
						settleLast();
				}
			});
		}
		return promise.future;
	}

	/**
	 * Runs `work` on a thread of its own named `name` (`"async-worker"` by default), and settles with what it returned,
	 * or with `Err` of the exception it threw: a failure on the worker reaches the observers as a value.
	 *
	 * `deliverOn` settles the future, so every callback runs where that scheduler runs its tasks: give it the owner's
	 * (`UiHostContext.scheduler` in a UI, `AsyncLoop.current()` elsewhere). Without it, a call from work that `AsyncLoop.run`
	 * runs settles there; else the future settles on the worker, and a callback runs there, or on the thread registering it
	 * when the work has already ended.
	 *
	 * `work` gets a token to poll, cancelled by the future's `cancel` or by `token`. `cancel` settles the future as
	 * `Cancelled` at once; after `token` alone is cancelled it does so when `work` ends. Either way the result is dropped.
	 * A `token` already cancelled starts no thread. `stopObserving` leaves the work running.
	 *
	 * Wasm has one thread: `work` runs inside this call, then the future settles through `deliverOn`, or before returning
	 * without one.
	 */
	public static function offThread<T>(escaping work:CancellationToken->T, ?deliverOn:Scheduler,
			?token:CancellationToken, ?name:String):Future<Result<T, Exception>> {
		if (work == null) throw Exception("Future.offThread requires work");
		if (token != null && token.isCancelled()) return cancelled();
		final target:Null<Scheduler> = deliverOn ?? AsyncLoop.running();
		final source = CancellationSource();
		final promise = Promise<Result<T, Exception>>();
		promise.setControls(() -> {
			// Deferred: a callback of the work's token that throws cannot leave the future pending.
			defer promise.cancel();
			source.cancel();
		});
		final link:Null<Disposable> = token?.onCancel(() -> {
			source.cancel();
		});
		final run = () -> {
			final ended:Outcome<Result<T, Exception>> = source.isCancelled()
				? Cancelled : Success(attempt(work, source.token()));
			final settle = () -> {
				link?.dispose();
				promise.resolve(source.isCancelled() ? Cancelled : ended);
			};
			if (target == null) settle();
			else target.schedule(settle);
		};
		#if wasm
		run();
		#else
		if (target == null) promise.future.guard = Mutex();
		try Thread.spawn(name ?? "async-worker", run) catch (error:Exception) {
			link?.dispose();
			throw error;
		}
		#end
		return promise.future;
	}

	static function attempt<T>(work:CancellationToken->T, token:CancellationToken):Result<T, Exception> {
		try return Ok(work(token)) catch (error:Exception) return Err(error);
	}

	/**
	 * Calls `callback` with the outcome once the future settles, or now when it has. Returns the future, to chain.
	 * A failure is then the callback's to handle, and is not reported as unobserved.
	 */
	public function onComplete(escaping callback:Outcome<T>->Void):Future<T> {
		if (callback == null) throw Exception("Future callback cannot be null");
		_ = observe();
		return whenSettled(callback);
	}

	/**
	 * Answers `outcome`, for code that handles it, whenever the future settles: a failure is not reported as unobserved.
	 */
	public function observe():Null<Outcome<T>> {
		observed = true;
		final failure = unobserved;
		if (failure != null) {
			failure.settled = true;
			unobserved = null;
		}
		return outcome;
	}

	/**
	 * `onComplete` for bookkeeping, such as to release what the operation used: a failure is still reported as unobserved
	 * when nothing else observes it.
	 */
	public function whenSettled(escaping callback:Outcome<T>->Void):Future<T> {
		lock();
		final settled = outcome;
		if (settled == null) {
			final kept = Supervisor.used ? Supervisor.keep(callback) : callback;
			if (waiter == null && this.callback == null) this.callback = kept;
			else keepLater(kept);
		}
		unlock();
		if (settled != null) callback(settled);
		return this;
	}

	function keepLater(escaping callback:Outcome<T>->Void):Void {
		final list = callbacks;
		if (list == null) callbacks = [callback];
		else list.push(callback);
	}

	/**
	 * Has `task`, an async function, resumed once the future settles, and answers true; or answers false when it has. Once this
	 * answered true another thread may be running the task.
	 */
	internal override function attach(task:FutureState):Bool {
		lock();
		final pending = outcome == null;
		if (pending) {
			observed = true;
			if (waiter == null && callback == null) waiter = task;
			else keepLater(_ -> task.resume());
		}
		unlock();
		return pending;
	}

	/** Whether the future has settled: succeeded, failed, been cancelled or stopped. */
	public function isComplete():Bool return outcome != null;

	/**
	 * Whether `cancel` would make a request: the future is pending, its producer can cancel it, and none was made yet.
	 */
	public function canCancel():Bool return outcome == null && !cancellationRequested && cancellable();

	/** Whether something takes a request to cancel. */
	function cancellable():Bool return cancellation != null;

	/** Makes the request that `cancel` was called for, of a future that is `cancellable`. */
	function requestCancellation():Void {
		final action = cancellation;
		if (action != null) action();
	}

	/** Whether `cancel` made a request the producer has not yet settled the future for. */
	public function isCancellationRequested():Bool return outcome == null && cancellationRequested;

	/** Requests cancellation; the producer settles the future. False means no request was made. */
	public override function cancel():Bool {
		if (!canCancel()) return false;
		cancellationRequested = true;
		try requestCancellation() catch (error:Exception) {
			if (outcome == null) cancellationRequested = false;
			throw error;
		}
		return true;
	}

	/** Detaches tracking and settles as Stopped without cancelling the work. */
	public function stopObserving():Bool {
		if (outcome != null) return false;
		finish(Stopped, detach);
		return true;
	}

	@:allow(std.async.Promise)
	function setControls(cancel:Null<Void->Void>, detach:Null<Void->Void>):Void {
		this.cancellation = cancel;
		this.detach = detach;
	}

	@:allow(std.async.Promise)
	@:noWarning("throw-non-exception")
	function finish(value:Outcome<T>, ?beforeCallbacks:Void->Void):Void {
		lock();
		if (outcome != null) {
			unlock();
			return;
		}
		outcome = value;
		cancellation = null;
		detach = null;
		cancellationRequested = false;
		final task = waiter, first = callback, later = callbacks;
		waiter = null;
		callback = null;
		callbacks = null;
		unlock();
		var failure:Null<Exception> = null;
		if (beforeCallbacks != null)
			try beforeCallbacks() catch (error:Exception) {
				failure = error;
			}
		if (task != null)
			try task.resume() catch (error:Exception) {
				if (failure == null)
					failure = error;
			}
			else if (first != null)
				try first(value) catch (error:Exception) {
					if (failure == null)
						failure = error;
				}
		if (later != null) {
			for (callback in later) {
				try callback(value) catch (error:Exception) {
					if (failure == null)
						failure = error;
				}
			}
		}
		if (!observed)
			switch value {
				case Failed(error):
					final watched = UnobservedFailure.watch(error);
					if (watched != null)
						unobserved = watched;
					else if (failure == null)
						UnobservedFailure.rethrow(error);
				case Success(_), Cancelled, Stopped:
			}
		if (failure != null) throw failure;
	}

	inline function lock():Void {
		#if !wasm
		guard?.acquire();
		#end
	}

	inline function unlock():Void {
		#if !wasm
		guard?.release();
		#end
	}
}

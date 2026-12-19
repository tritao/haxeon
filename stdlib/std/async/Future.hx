package std.async;

/**
 * One-shot completion owned by a single thread. There is no background scheduler.
 * Producers deliver completion on the owner's poll or tick and must post there
 * first if work finishes elsewhere. Callbacks run on the owner, immediately if
 * already settled.
 */
class Future<T> {
	var cancellation:Null<Void->Void>;
	var detach:Null<Void->Void>;
	var cancellationRequested:Bool = false;
	var callbacks:Null<Array<Outcome<T>->Void>> = null;
	/** The settled outcome once complete, or `null` while pending. */
	public var outcome(default, null):Null<Outcome<T>>;

	@:allow(std.async.Promise)
	private function new() {}

	/** Returns an already-settled `Future<T>` with `Success(value)`, without allocating a `Promise`. */
	public static function resolved<T>(value:T):Future<T> {
		final future = new Future<T>();
		future.outcome = Success(value);
		return future;
	}

	/** Returns an already-settled `Future<Void>` with `Success()`, without allocating a `Promise`. */
	public static function resolvedVoid():Future<Void> {
		final future = new Future<Void>();
		future.outcome = Success();
		return future;
	}

	/** Returns an already-settled `Future<T>` with `outcome`, without allocating a `Promise`. */
	public static function fromOutcome<T>(outcome:Outcome<T>):Future<T> {
		if (outcome == null) throw new Exception("Future outcome cannot be null");
		final future = new Future<T>();
		future.outcome = outcome;
		return future;
	}

	/** Returns an already-settled `Future<T>` with `Cancelled`, without allocating a `Promise`. */
	public static function cancelled<T>():Future<T> {
		final future = new Future<T>();
		future.outcome = Cancelled;
		return future;
	}

	/** Returns an already-settled `Future<T>` with `Stopped`, without allocating a `Promise`. */
	public static function stopped<T>():Future<T> {
		final future = new Future<T>();
		future.outcome = Stopped;
		return future;
	}

	/**
	 * Settles with every future's value in input order once all succeed, or immediately with the first
	 * non-success outcome (`Cancelled` or `Stopped`). An empty array settles immediately with `[]`.
	 */
	public static function all<T>(futures:Array<Future<T>>):Future<Array<T>> {
		final count = futures.length;
		if (count == 0)
			return resolved([]);
		final promise = new Promise<Array<T>>();
		final results:Array<Null<T>> = [];
		for (_ in 0...count)
			results.push(null);
		var remaining = count;
		var settled = false;
		promise.setControls(() -> {
			for (future in futures)
				future.cancel();
		});
		for (i in 0...count) {
			if (settled || promise.future.isComplete())
				break;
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
	 * Settles with the first outcome (`Success`, `Cancelled`, or `Stopped`) among `futures`, ignoring later
	 * settlements. An empty array remains pending.
	 */
	public static function race<T>(futures:Array<Future<T>>):Future<T> {
		final promise = new Promise<T>();
		promise.setControls(() -> {
			for (future in futures)
				future.cancel();
		});
		for (future in futures) {
			if (promise.future.isComplete())
				break;
			future.onComplete(outcome -> promise.resolve(outcome));
		}
		return promise.future;
	}

	/**
	 * Settles with the first `Success` among `futures`, ignoring earlier `Cancelled` or `Stopped` outcomes.
	 * When `futures` is empty or every future settles without succeeding, settles as `Cancelled` (or `Stopped`
	 * if every future settled as `Stopped`).
	 */
	public static function any<T>(futures:Array<Future<T>>):Future<T> {
		final count = futures.length;
		if (count == 0)
			return cancelled();
		final promise = new Promise<T>();
		var remaining = count;
		var sawCancelled = false;
		promise.setControls(() -> {
			for (future in futures)
				future.cancel();
		});
		for (future in futures) {
			if (promise.future.isComplete())
				break;
			future.onComplete(outcome -> {
				if (promise.future.isComplete())
					return;
				switch outcome {
					case Success(value):
						promise.complete(value);
					case Cancelled:
						sawCancelled = true;
						remaining--;
						if (remaining == 0)
							promise.resolve(Cancelled);
					case Stopped:
						remaining--;
						if (remaining == 0)
							promise.resolve(sawCancelled ? Cancelled : Stopped);
				}
			});
		}
		return promise.future;
	}

	/** Calls `callback` with the outcome once the future settles, or now when it has. Returns the future, to chain. */
	public function onComplete(@:escaping callback:Outcome<T>->Void):Future<T> {
		if (callback == null) throw new Exception("Future callback cannot be null");
		if (outcome != null) callback(outcome);
		else {
			var list = callbacks;
			if (list == null) {
				list = [];
				callbacks = list;
			}
			list.push(callback);
		}
		return this;
	}

	/** Whether the future has settled: succeeded, been cancelled or stopped. */
	public function isComplete():Bool return outcome != null;

	/**
	 * Whether `cancel` would make a request: the future is pending, its producer can cancel it, and none was made yet.
	 */
	public function canCancel():Bool return outcome == null && cancellation != null && !cancellationRequested;

	/** Whether `cancel` made a request the producer has not yet settled the future for. */
	public function isCancellationRequested():Bool return outcome == null && cancellationRequested;

	/** Requests cancellation; the producer settles the future. False means no request was made. */
	public function cancel():Bool {
		var action = cancellation;
		if (outcome != null || cancellationRequested || action == null) return false;
		cancellationRequested = true;
		try action() catch (error:Exception) {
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
		if (outcome != null) return;
		outcome = value;
		cancellation = null;
		detach = null;
		cancellationRequested = false;
		var pending = callbacks;
		callbacks = null;
		var failure:Null<Exception> = null;
		if (beforeCallbacks != null)
			try beforeCallbacks() catch (error:Exception) {
				failure = error;
			}
		if (pending != null) {
			for (callback in pending) {
				try callback(value) catch (error:Exception) {
					if (failure == null)
						failure = error;
				}
			}
		}
		if (failure != null) throw failure.unwrap();
	}
}

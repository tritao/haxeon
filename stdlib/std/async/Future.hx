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
	var outcome:Null<Outcome<T>>;

	@:allow(std.async.Promise)
	private function new() {}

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

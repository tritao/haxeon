package std.thread;

import std.RuntimeError;
import std.RuntimeErrorKind;

/**
 * Read-only cooperative cancellation handle shared with work running on one or more threads.
 *
 * Obtain a token from `CancellationSource.token()`. Pass it into long-running or parallel work so callers can poll
 * `isCancelled()`, call `throwIfCancelled()`, or register callbacks with `onCancel` to abort cooperatively.
 */
@:threadSafe
class CancellationToken {
	final state:CancellationState;

	internal function new(state:CancellationState)
		this.state = state;

	/** Returns `true` once the owning `CancellationSource` has been cancelled. */
	public function isCancelled():Bool
		return state.cancelled.load();

	/** Throws a `RuntimeError` if cancellation has been requested. */
	public function throwIfCancelled():Void {
		if (state.cancelled.load())
			throw new RuntimeError(RuntimeErrorKind.InvalidState, "Operation was cancelled");
	}

	/**
	 * Registers `callback` to run when the owning `CancellationSource` is cancelled, or immediately if already
	 * cancelled. Dispose the returned handle to unregister `callback` before cancellation; disposal is idempotent.
	 */
	public function onCancel(@:escaping callback:Void->Void):Disposable {
		if (callback == null)
			throw new Exception("cancellation callback must not be null");
		return state.register(callback);
	}
}

/**
 * Owns a cooperative cancellation state and exposes a read-only `CancellationToken` for consumers.
 *
 * Calling `cancel()` transitions the source once from active to cancelled, notifies registered `onCancel` callbacks,
 * and is safe to call from any thread.
 */
@:threadSafe
class CancellationSource {
	final state = new CancellationState();
	final sharedToken:CancellationToken;

	/** Creates an uncancelled source. */
	public function new()
		sharedToken = new CancellationToken(state);

	/** Returns the read-only `CancellationToken` observed by workers. */
	public function token():CancellationToken
		return sharedToken;

	/** Returns `true` if `cancel()` has already been called. */
	public function isCancelled():Bool
		return state.cancelled.load();

	/**
	 * Marks this source cancelled and invokes any registered `onCancel` callbacks.
	 * Returns `true` if this call performed the transition from uncancelled to cancelled, `false` if already cancelled.
	 */
	public function cancel():Bool
		return state.cancel();
}

@:threadSafe
internal class CancellationState {
	public final cancelled = new AtomicBool(false);
	final mutex = new Mutex();
	final listeners:Array<CancellationRegistration> = [];

	public function new() {}

	public function register(@:escaping callback:Void->Void):Disposable {
		if (cancelled.load()) {
			callback();
			return CancellationRegistration.inert;
		}
		var runNow = false;
		var registration:Null<CancellationRegistration> = null;
		mutex.acquire();
		if (cancelled.load()) {
			runNow = true;
		} else {
			final entry = new CancellationRegistration(this, callback);
			listeners.push(entry);
			registration = entry;
		}
		mutex.release();
		if (runNow) {
			callback();
			return CancellationRegistration.inert;
		}
		return registration ?? CancellationRegistration.inert;
	}

	public function unregister(registration:CancellationRegistration):Void {
		mutex.acquire();
		defer mutex.release();
		if (registration.callback == null)
			return;
		registration.callback = null;
		for (i in 0...listeners.length) {
			if (listeners[i] == registration) {
				listeners.splice(i, 1);
				break;
			}
		}
	}

	public function cancel():Bool {
		if (!cancelled.compareExchange(false, true))
			return false;
		final toRun:Array<Void->Void> = [];
		mutex.acquire();
		for (entry in listeners) {
			final cb = entry.callback;
			entry.callback = null;
			if (cb != null)
				toRun.push(cb);
		}
		listeners.truncate(0);
		mutex.release();
		var failure:Null<Exception> = null;
		for (cb in toRun) {
			try {
				cb();
			} catch (error:Exception) {
				if (failure == null)
					failure = error;
			}
		}
		if (failure != null)
			throw failure;
		return true;
	}
}

@:threadSafe
internal class CancellationRegistration implements Disposable {
	public static final inert:Disposable = new CancellationRegistration(null, null);

	final state:Null<CancellationState>;
	public var callback:Null<Void->Void>;

	public function new(state:Null<CancellationState>, callback:Null<Void->Void>) {
		this.state = state;
		this.callback = callback;
	}

	public function dispose():Void {
		final owner = state;
		if (owner != null)
			owner.unregister(this);
	}
}

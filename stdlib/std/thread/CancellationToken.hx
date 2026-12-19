package std.thread;

import std.RuntimeError;
import std.RuntimeErrorKind;

/**
 * Read-only cooperative cancellation handle shared with work running on one or more threads.
 *
 * Obtain a token from `CancellationSource.token()`. Pass it into long-running or parallel work so callers can poll
 * `isCancelled()` or call `throwIfCancelled()` to abort cooperatively.
 */
@:threadSafe
class CancellationToken {
	final cancelled:AtomicBool;

	internal function new(cancelled:AtomicBool)
		this.cancelled = cancelled;

	/** Returns `true` once the owning `CancellationSource` has been cancelled. */
	public function isCancelled():Bool
		return cancelled.load();

	/** Throws a `RuntimeError` if cancellation has been requested. */
	public function throwIfCancelled():Void {
		if (cancelled.load())
			throw new RuntimeError(RuntimeErrorKind.InvalidState, "Operation was cancelled");
	}
}

/**
 * Owns a cooperative cancellation state and exposes a read-only `CancellationToken` for consumers.
 *
 * Calling `cancel()` transitions the source once from active to cancelled and is safe to call from any thread.
 */
@:threadSafe
class CancellationSource {
	final cancelled = new AtomicBool(false);
	final sharedToken:CancellationToken;

	/** Creates an uncancelled source. */
	public function new()
		sharedToken = new CancellationToken(cancelled);

	/** Returns the read-only `CancellationToken` observed by workers. */
	public function token():CancellationToken
		return sharedToken;

	/** Returns `true` if `cancel()` has already been called. */
	public function isCancelled():Bool
		return cancelled.load();

	/**
	 * Marks this source cancelled.
	 * Returns `true` if this call performed the transition from uncancelled to cancelled, `false` if already cancelled.
	 */
	public function cancel():Bool
		return cancelled.compareExchange(false, true);
}

package std.async;

/**
 * How one asynchronous operation ended for its observers. An operation whose failures are expected gives them in its
 * value (`Future<Result<T, E>>`); `Failed` is for what it throws, which an `await` throws again.
 */
enum Outcome<T> {
	/** The operation completed with `value`. */
	Success(value:T);

	/** The operation threw `error`; a thrown value that is no exception comes in a `ValueException`. */
	Failed(error:Exception);

	/** The operation was cancelled. */
	Cancelled;

	/** Observation ended explicitly; work may still be running. */
	Stopped;
}

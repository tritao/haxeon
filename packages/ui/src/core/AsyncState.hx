package haxeon.ui.core;

/**
 * Lifecycle state of a UI-managed asynchronous operation (`AsyncTask` or `AsyncResource`).
 *
 * Expected failures belong in `T` (for example `AsyncState<Result<V, E>>`), matching `std.async.Outcome`.
 */
enum AsyncState<T> implements Equatable {
	/** No operation has been started yet, or the task was reset. */
	Idle;

	/** An operation is currently in flight. */
	Loading;

	/** The latest operation completed with `value`. */
	Ready(value:T);

	/** The latest operation threw `error`, which is reported too unless something observes its future. */
	Failed(error:Exception);

	/** The latest operation was cancelled before producing a value. */
	Cancelled;

	/** Observation of the latest operation stopped. */
	Stopped;

	/** Compares two states for reactive change detection. */
	public function equals(other:AsyncState<T>):Bool {
		return switch [this, other] {
			case [Idle, Idle] | [Loading, Loading] | [Cancelled, Cancelled] | [Stopped, Stopped]: true;
			case [Failed(a), Failed(b)]: a == b;
			case [Ready(a), Ready(b)]:
				// Monomorphized non-Equatable enums (e.g. Result<V, Exception>) require Dynamic so
				// Equality.sameForChange dispatches to runtime change equality instead of E1025.
				final left:Dynamic = a;
				final right:Dynamic = b;
				std.Equality.sameForChange(left, right);
			case _: false;
		};
	}
}

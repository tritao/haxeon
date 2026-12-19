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

	/** The latest operation was cancelled before producing a value. */
	Cancelled;

	/** Observation of the latest operation stopped. */
	Stopped;

	/** Compares two states for reactive change detection. */
	public function equals(other:AsyncState<T>):Bool {
		return switch [this, other] {
			case [Idle, Idle] | [Loading, Loading] | [Cancelled, Cancelled] | [Stopped, Stopped]: true;
			case [Ready(a), Ready(b)]:
				final left:Dynamic = a;
				final right:Dynamic = b;
				haxeon.Equality.sameForChange(left, right);
			case _: false;
		};
	}
}

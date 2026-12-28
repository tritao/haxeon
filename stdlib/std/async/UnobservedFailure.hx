package std.async;

/**
 * The exception of a future that failed before anything observed it. It is reported unless something does so in the same
 * turn, as an `await` of the call that made the future does: to the `Supervisor` of the work that failed, or else out of
 * the thread's `EventDriver`.
 */
internal class UnobservedFailure {
	public final error:Exception;

	/** Whether the future was observed since, or the failure reported. */
	public var settled = false;

	private function new(error:Exception)
		this.error = error;

	/** Has `error` reported in time, or answers null when this thread has neither a supervisor nor a driver to do it. */
	internal static function watch(error:Exception):Null<UnobservedFailure> {
		final supervisor = Supervisor.used ? Supervisor.current() : null;
		if (supervisor != null) {
			final failure = UnobservedFailure(error);
			supervisor.unobserved.push(failure);
			return failure;
		}
		if (AsyncLoop.current() == null)
			return null;
		final failure = UnobservedFailure(error);
		AsyncLoop.reportLater(failure);
		return failure;
	}

	/** Throws the exception, unless the future was observed or this was called before. */
	public function report():Void {
		if (settled)
			return;
		settled = true;
		rethrow(error);
	}

	/** Throws what `error` was caught as: itself, or the value it wraps. */
	@:noReturn
	@:noWarning("throw-non-exception")
	internal static function rethrow(error:Exception):Void {
		final thrown:Null<Dynamic> = error.unwrap();
		if (thrown == null)
			throw error;
		throw thrown;
	}
}

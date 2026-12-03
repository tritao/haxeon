package std.time;

/**
 * Where code that keeps deadlines reads the time: the monotonic clock (`MonotonicTime.shared`), or a `ManualTime` a test
 * moves by hand, so that timeouts and retries can be tested without waiting.
 */
interface TimeSource {
	/** The instant it is now. A later reading is never earlier. */
	function now():Instant;
}

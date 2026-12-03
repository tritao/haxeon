package std.time;

/** The monotonic clock as a `TimeSource`: what `Instant.now()` reads. */
class MonotonicTime implements TimeSource {
	/** The one there is. */
	public static final shared:MonotonicTime = new MonotonicTime();

	function new() {}

	public function now():Instant
		return Instant.now();
}

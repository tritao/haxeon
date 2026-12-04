package std.time;

/** A `TimeSource` that stands still until it is moved: a test makes time pass with `advance`. */
class ManualTime implements TimeSource {
	var current:Instant;

	/** Starts at the instant it is made. */
	public function new()
		current = Instant.now();

	public function now():Instant
		return current;

	/** Moves the time `seconds` forward. Time does not go back, so a negative count throws. */
	public function advance(seconds:Float):Void {
		if (seconds < 0)
			throw new std.Exception('the time cannot go back: $seconds seconds is negative');
		current = current.after(seconds);
	}
}

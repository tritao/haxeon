package std.time;

@:hlNative("haxeon_runtime", "__sys_monotonic_time")
internal extern function monotonicSeconds():Float;

/**
 * A point on the monotonic clock, which never goes back: what elapsed time and deadlines are measured on. A change to the
 * system's time moves no instant. Its seconds count from an unspecified start, so an instant means nothing to another
 * process; a timestamp to keep or show is `Clock.unixTime()`.
 */
abstract Instant(Float) {
	inline function new(seconds:Float)
		this = seconds;

	/** The instant it is now. */
	public static inline function now():Instant
		return new Instant(monotonicSeconds());

	/** The zero instant: a fixed origin for deterministic clocks such as `ManualTime`. */
	public static inline function zero():Instant
		return new Instant(0.0);

	/** The seconds since this instant. */
	public inline function elapsed():Float
		return monotonicSeconds() - this;

	/** The seconds from `earlier` to this instant: negative when `earlier` is later. */
	public inline function secondsSince(earlier:Instant):Float
		return this - earlier.seconds();

	/** The instant `seconds` after this one (before it, for a negative count): a deadline, from `Instant.now()`. */
	public inline function after(seconds:Float):Instant
		return new Instant(this + seconds);

	/** The instant `duration` after this one: a deadline, from `Instant.now()`. Throws for `Duration.forever()`. */
	public inline function afterDuration(duration:Duration):Instant {
		if (duration.isForever())
			throw new Exception("a wait without limit has no deadline");
		return new Instant(this + duration.inSeconds());
	}

	/** Whether this instant comes before `other`. */
	public inline function isBefore(other:Instant):Bool
		return this < other.seconds();

	inline function seconds():Float
		return this;
}

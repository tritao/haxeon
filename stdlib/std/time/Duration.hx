package std.time;

/**
 * A span of time to wait or measure: a finite, non-negative count of seconds, or `forever`, a wait without limit. It is
 * never NaN: every way to make one rejects it, so a timeout that was not a number fails where it is made rather than
 * where it is waited on. `forever` is longer than every finite span, and adding to it leaves it forever.
 */
abstract Duration(Float) {
	inline function new(seconds:Float)
		this = seconds;

	/** A span of `value` seconds: throws when `value` is NaN or negative. */
	public static inline function seconds(value:Float):Duration {
		if (value.isNaN())
			throw Exception("a duration cannot be NaN");
		if (value < 0)
			throw Exception('the duration $value seconds is negative');
		return Duration(value);
	}

	/** A span of `value` milliseconds: throws when `value` is NaN or negative. */
	public static inline function milliseconds(value:Float):Duration {
		if (value.isNaN())
			throw Exception("a duration cannot be NaN");
		if (value < 0)
			throw Exception('the duration $value milliseconds is negative');
		return Duration(value / 1000.0);
	}

	/** The empty span: a timeout that does not wait. */
	public static inline function zero():Duration
		return Duration(0.0);

	/** The span without limit: a timeout that waits as long as it takes. */
	public static inline function forever():Duration
		return Duration(-1.0);

	/**
	 * The span a timeout in seconds stands for, as the `Float` timeout parameters take one: a negative count is
	 * `forever`, any other is that many seconds. Throws when `timeoutSeconds` is NaN.
	 */
	public static function fromTimeoutSeconds(timeoutSeconds:Float):Duration {
		if (timeoutSeconds.isNaN())
			throw Exception("a timeout cannot be NaN");
		return timeoutSeconds < 0 ? forever() : Duration(timeoutSeconds);
	}

	/** The span in seconds, or -1 for `forever`: the `Float` timeout this span stands for. */
	public inline function inSeconds():Float
		return this;

	/** The span in milliseconds, or -1 for `forever`. */
	public inline function inMilliseconds():Float
		return isForever() ? -1.0 : this * 1000.0;

	/** Whether this is the empty span. */
	public inline function isZero():Bool
		return this == 0;

	/** Whether this is the span without limit. */
	public inline function isForever():Bool
		return this < 0;

	/**
	 * The span as the runtime's natives take a timeout: whole milliseconds rounded up, so a short wait never becomes none;
	 * -1 for `forever`; a span past the largest `Int` count of milliseconds is clamped to it.
	 */
	public function toNativeMillis():Int
		return isForever() ? -1 : this > 2147483 ? 2147483647 : (this * 1000).ceil().toInt();

	/** The order of `a` and `b`: negative when `a` is shorter, zero when they are equal, positive when it is longer. */
	static function order(a:Duration, b:Duration):Int {
		var left = a.inSeconds();
		var right = b.inSeconds();
		if (left < 0)
			return right < 0 ? 0 : 1;
		if (right < 0)
			return -1;
		return left < right ? -1 : left > right ? 1 : 0;
	}

	/** Whether `a` is shorter than `b`. */
	@:op(A < B) @:pure public static function shorter(a:Duration, b:Duration):Bool
		return order(a, b) < 0;

	/** Whether `a` is at most as long as `b`. */
	@:op(A <= B) @:pure public static function notLonger(a:Duration, b:Duration):Bool
		return order(a, b) <= 0;

	/** Whether `a` is longer than `b`. */
	@:op(A > B) @:pure public static function longer(a:Duration, b:Duration):Bool
		return order(a, b) > 0;

	/** Whether `a` is at least as long as `b`. */
	@:op(A >= B) @:pure public static function notShorter(a:Duration, b:Duration):Bool
		return order(a, b) >= 0;

	/** Whether `a` and `b` are the same span. */
	@:op(A == B) @:pure public static function equal(a:Duration, b:Duration):Bool
		return order(a, b) == 0;

	/** Whether `a` and `b` are different spans. */
	@:op(A != B) @:pure public static function unequal(a:Duration, b:Duration):Bool
		return order(a, b) != 0;

	/** The span of `a` then `b`: `forever` when either is. */
	@:op(A + B) @:pure public static function add(a:Duration, b:Duration):Duration {
		if (a.isForever() || b.isForever())
			return forever();
		return Duration(a.inSeconds() + b.inSeconds());
	}

	/**
	 * The span left of `a` after `b`: `zero` when `b` is at least as long as `a`, and `forever` when `a` is forever and `b`
	 * is finite.
	 */
	@:op(A - B) @:pure public static function subtract(a:Duration, b:Duration):Duration {
		if (notShorter(b, a))
			return zero();
		return a.isForever() ? forever() : Duration(a.inSeconds() - b.inSeconds());
	}
}

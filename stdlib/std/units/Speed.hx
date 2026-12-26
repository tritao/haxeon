package std.units;

/**
 * A linear velocity or speed stored in canonical SI metres per second (`m/s`). Zero-overhead `abstract(Float)` with no
 * implicit `Float` conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Speed(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "linear_velocity";

	/** Canonical SI metre per second (`1 m/s`). */
	unit m_s = 1.0;

	/** Millimetre per second (`1e-3 m/s`). */
	unit mm_s = 1e-3;

	/** Kilometre per hour (`1 / 3.6 m/s`). */
	unit km_h = 1.0 / 3.6;

	inline function new(metresPerSecond:Float)
		this = metresPerSecond;

	/** Construct a speed from metres per second (`m/s`). */
	public static inline function mps(value:Float):Speed
		return new Speed(value);

	/** Construct a speed from millimetres per second (`mm/s`). */
	public static inline function mmps(value:Float):Speed
		return new Speed(value * 1e-3);

	/** Construct a speed from kilometres per hour (`km/h`). */
	public static inline function kmh(value:Float):Speed
		return new Speed(value / 3.6);

	/** Zero speed (`0 m/s`). */
	public static inline function zero():Speed
		return new Speed(0.0);

	/** Value in metres per second (`m/s`). */
	public inline function toMps():Float
		return this;

	/** Value in millimetres per second (`mm/s`). */
	public inline function toMmps():Float
		return this * 1e3;

	/** Value in kilometres per hour (`km/h`). */
	public inline function toKmh():Float
		return this * 3.6;

	/** Absolute value of this speed. */
	public inline function abs():Speed
		return new Speed(this.abs());

	/** Lesser of this speed and `other`. */
	public inline function min(other:Speed):Speed
		return new Speed(this.min(other.toMps()));

	/** Greater of this speed and `other`. */
	public inline function max(other:Speed):Speed
		return new Speed(this.max(other.toMps()));

	/** Clamp this speed to `[lo, hi]`. */
	public inline function clamp(lo:Speed, hi:Speed):Speed
		return new Speed(this.clamp(lo.toMps(), hi.toMps()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Speed, tolerance:Speed):Bool
		return (this - other.toMps()).abs() <= tolerance.toMps();

	/** Whether this speed is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI metres per second. */
	public function toString():String
		return '${this}m/s';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Speed, b:Speed):Speed
		return new Speed(a.toMps() + b.toMps());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Speed, b:Speed):Speed
		return new Speed(a.toMps() - b.toMps());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Speed):Speed
		return new Speed(-a.toMps());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Speed, factor:Float):Speed
		return new Speed(a.toMps() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Speed):Speed
		return new Speed(factor * a.toMps());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Speed, factor:Int):Speed
		return new Speed(a.toMps() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Speed):Speed
		return new Speed(factor * a.toMps());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Speed, divisor:Float):Speed
		return new Speed(a.toMps() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Speed, divisor:Int):Speed
		return new Speed(a.toMps() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Speed, b:Speed):Float
		return a.toMps() / b.toMps();

	/** Compute `Length` via `A * B` (`distance`). */
	@:op(A * B) @:pure public static inline function distance(speed:Speed, time:Time):Length
		return Length.m(speed.toMps() * time.toS());

	/** Compute `Length` via `A * B` (`distanceLeft`). */
	@:op(A * B) @:pure public static inline function distanceLeft(time:Time, speed:Speed):Length
		return Length.m(time.toS() * speed.toMps());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Speed, b:Speed):Bool
		return a.toMps() < b.toMps();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Speed, b:Speed):Bool
		return a.toMps() <= b.toMps();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Speed, b:Speed):Bool
		return a.toMps() > b.toMps();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Speed, b:Speed):Bool
		return a.toMps() >= b.toMps();
}

package std.units;

import std.time.Duration;

/**
 * A signed physical time interval stored in canonical SI seconds (`s`). Unlike `std.time.Duration` (non-negative wait
 * timeouts with a `forever` sentinel), `Time` supports negative offsets for kinematics, trajectories, and control laws.
 * Zero-overhead `abstract(Float)` automatically satisfying `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Time(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "time";

	/** Canonical SI second (`1 s`). */
	unit s = 1.0;

	/** Millisecond (`1e-3 s`). */
	unit ms = 1e-3;

	/** Microsecond (`1e-6 s`). */
	unit us = 1e-6;

	/** Nanosecond (`1e-9 s`). */
	unit ns = 1e-9;

	/** Minute (`60 s`). */
	unit min = 60.0;

	inline function new(seconds:Float)
		this = seconds;

	/** Construct a time interval from seconds (`s`). */
	public static inline function s(value:Float):Time
		return new Time(value);

	/** Construct a time interval from milliseconds (`ms`). */
	public static inline function ms(value:Float):Time
		return new Time(value * 1e-3);

	/** Construct a time interval from microseconds (`us`). */
	public static inline function us(value:Float):Time
		return new Time(value * 1e-6);

	/** Construct a time interval from nanoseconds (`ns`). */
	public static inline function ns(value:Float):Time
		return new Time(value * 1e-9);

	/** Construct a time interval from minutes (`min`). */
	public static inline function minutes(value:Float):Time
		return new Time(value * 60.0);

	/** Zero time (`0 s`). */
	public static inline function zero():Time
		return new Time(0.0);

	/** Convert a finite `std.time.Duration` to `Time`. Throws on `Duration.forever()`. */
	public static inline function fromDuration(duration:Duration):Time {
		if (duration.isForever())
			throw new Exception("cannot convert Duration.forever() to Time");
		return new Time(duration.inSeconds());
	}

	/** Value in seconds (`s`). */
	public inline function toS():Float
		return this;

	/** Value in milliseconds (`ms`). */
	public inline function toMs():Float
		return this * 1e3;

	/** Value in microseconds (`us`). */
	public inline function toUs():Float
		return this * 1e6;

	/** Value in nanoseconds (`ns`). */
	public inline function toNs():Float
		return this * 1e9;

	/** Value in minutes (`min`). */
	public inline function toMinutes():Float
		return this / 60.0;

	/** Convert a non-negative finite `Time` to `std.time.Duration`. Throws if negative or NaN. */
	public inline function toDuration():Duration
		return Duration.seconds(this);

	/** Reciprocal frequency (`1 / period`). */
	public inline function frequency():Frequency
		return Frequency.hz(1.0 / this);

	/** Absolute value of this time interval. */
	public inline function abs():Time
		return new Time(this.abs());

	/** Lesser of this time interval and `other`. */
	public inline function min(other:Time):Time
		return new Time(this.min(other.toS()));

	/** Greater of this time interval and `other`. */
	public inline function max(other:Time):Time
		return new Time(this.max(other.toS()));

	/** Clamp this time interval to `[lo, hi]`. */
	public inline function clamp(lo:Time, hi:Time):Time
		return new Time(this.clamp(lo.toS(), hi.toS()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Time, tolerance:Time):Bool
		return (this - other.toS()).abs() <= tolerance.toS();

	/** Whether this time interval is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI seconds. */
	public function toString():String
		return '${this}s';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Time, b:Time):Time
		return new Time(a.toS() + b.toS());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Time, b:Time):Time
		return new Time(a.toS() - b.toS());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Time):Time
		return new Time(-a.toS());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Time, factor:Float):Time
		return new Time(a.toS() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Time):Time
		return new Time(factor * a.toS());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Time, factor:Int):Time
		return new Time(a.toS() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Time):Time
		return new Time(factor * a.toS());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Time, divisor:Float):Time
		return new Time(a.toS() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Time, divisor:Int):Time
		return new Time(a.toS() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Time, b:Time):Float
		return a.toS() / b.toS();

	/** Compute `Float` via `A * B` (`cycles`). */
	@:op(A * B) @:pure public static inline function cycles(time:Time, frequency:Frequency):Float
		return time.toS() * frequency.toHz();

	/** Compute `Float` via `A * B` (`cyclesLeft`). */
	@:op(A * B) @:pure public static inline function cyclesLeft(frequency:Frequency, time:Time):Float
		return frequency.toHz() * time.toS();

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Time, b:Time):Bool
		return a.toS() < b.toS();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Time, b:Time):Bool
		return a.toS() <= b.toS();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Time, b:Time):Bool
		return a.toS() > b.toS();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Time, b:Time):Bool
		return a.toS() >= b.toS();
}

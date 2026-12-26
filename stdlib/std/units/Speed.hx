package std.units;

import std.units.Dimensions.*;

/**
 * A linear velocity or speed stored in canonical SI metres per second (`m/s`). Zero-overhead `abstract(Float)` with no
 * implicit `Float` conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Speed(Float) dimension Length * Time^-1 {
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
}

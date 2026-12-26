package std.units;

import std.units.Dimensions.*;

/**
 * An electrical current stored in canonical SI amperes (`A`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Current(Float) dimension Current {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "current";

	/** Canonical SI ampere (`1 A`). */
	unit A = 1.0;

	/** Milliampere (`1e-3 A`). */
	unit mA = 1e-3;

	/** Microampere (`1e-6 A`). */
	unit uA = 1e-6;

	inline function new(amperes:Float)
		this = amperes;

	/** Construct a current from amperes (`A`). */
	public static inline function amps(value:Float):Current
		return new Current(value);

	/** Construct a current from amperes (`A`). */
	public static inline function a(value:Float):Current
		return new Current(value);

	/** Construct a current from milliamperes (`mA`). */
	public static inline function ma(value:Float):Current
		return new Current(value * 1e-3);

	/** Construct a current from microamperes (`uA`). */
	public static inline function ua(value:Float):Current
		return new Current(value * 1e-6);

	/** Zero current (`0 A`). */
	public static inline function zero():Current
		return new Current(0.0);

	/** Value in amperes (`A`). */
	public inline function toAmps():Float
		return this;

	/** Value in amperes (`A`). */
	public inline function toA():Float
		return this;

	/** Value in milliamperes (`mA`). */
	public inline function toMa():Float
		return this * 1e3;

	/** Value in microamperes (`uA`). */
	public inline function toUa():Float
		return this * 1e6;

	/** Absolute value of this current. */
	public inline function abs():Current
		return new Current(this.abs());

	/** Lesser of this current and `other`. */
	public inline function min(other:Current):Current
		return new Current(this.min(other.toAmps()));

	/** Greater of this current and `other`. */
	public inline function max(other:Current):Current
		return new Current(this.max(other.toAmps()));

	/** Clamp this current to `[lo, hi]`. */
	public inline function clamp(lo:Current, hi:Current):Current
		return new Current(this.clamp(lo.toAmps(), hi.toAmps()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Current, tolerance:Current):Bool
		return (this - other.toAmps()).abs() <= tolerance.toAmps();

	/** Whether this current is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI amperes. */
	public function toString():String
		return '${this}A';
}

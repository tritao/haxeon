package std.units;

import std.units.Dimensions.*;

/**
 * A physical power stored in canonical SI watts (`W`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Power(Float) dimension Length^2 * Mass * Time^-3 {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "power";

	/** Canonical SI watt (`1 W`). */
	unit W = 1.0;

	/** Milliwatt (`1e-3 W`). */
	unit mW = 1e-3;

	/** Kilowatt (`1e3 W`). */
	unit kW = 1e3;

	/** Megawatt (`1e6 W`). */
	unit MW = 1e6;

	inline function new(watts:Float)
		this = watts;

	/** Construct a power from watts (`W`). */
	public static inline function watts(value:Float):Power
		return new Power(value);

	/** Construct a power from watts (`W`). */
	public static inline function w(value:Float):Power
		return new Power(value);

	/** Construct a power from milliwatts (`mW`). */
	public static inline function mw(value:Float):Power
		return new Power(value * 1e-3);

	/** Construct a power from kilowatts (`kW`). */
	public static inline function kw(value:Float):Power
		return new Power(value * 1e3);

	/** Construct a power from megawatts (`MW`). */
	public static inline function megawatts(value:Float):Power
		return new Power(value * 1e6);

	/** Zero power (`0 W`). */
	public static inline function zero():Power
		return new Power(0.0);

	/** Value in watts (`W`). */
	public inline function toWatts():Float
		return this;

	/** Value in watts (`W`). */
	public inline function toW():Float
		return this;

	/** Value in milliwatts (`mW`). */
	public inline function toMw():Float
		return this * 1e3;

	/** Value in kilowatts (`kW`). */
	public inline function toKw():Float
		return this * 1e-3;

	/** Value in megawatts (`MW`). */
	public inline function toMegawatts():Float
		return this * 1e-6;

	/** Absolute value of this power. */
	public inline function abs():Power
		return new Power(this.abs());

	/** Lesser of this power and `other`. */
	public inline function min(other:Power):Power
		return new Power(this.min(other.toWatts()));

	/** Greater of this power and `other`. */
	public inline function max(other:Power):Power
		return new Power(this.max(other.toWatts()));

	/** Clamp this power to `[lo, hi]`. */
	public inline function clamp(lo:Power, hi:Power):Power
		return new Power(this.clamp(lo.toWatts(), hi.toWatts()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Power, tolerance:Power):Bool
		return (this - other.toWatts()).abs() <= tolerance.toWatts();

	/** Whether this power is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI watts. */
	public function toString():String
		return '${this}W';
}

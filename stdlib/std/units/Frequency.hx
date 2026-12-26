package std.units;

import std.units.Dimensions.*;

/**
 * A physical frequency stored in canonical SI hertz (`Hz`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Frequency(Float) dimension Time^-1 {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "frequency";

	/** Canonical SI hertz (`1 Hz`). */
	unit Hz = 1.0;

	/** Kilohertz (`1e3 Hz`). */
	unit kHz = 1e3;

	/** Megahertz (`1e6 Hz`). */
	unit MHz = 1e6;

	inline function new(hertz:Float)
		this = hertz;

	/** Construct a frequency from hertz (`Hz`). */
	public static inline function hz(value:Float):Frequency
		return new Frequency(value);

	/** Construct a frequency from kilohertz (`kHz`). */
	public static inline function khz(value:Float):Frequency
		return new Frequency(value * 1e3);

	/** Construct a frequency from megahertz (`MHz`). */
	public static inline function mhz(value:Float):Frequency
		return new Frequency(value * 1e6);

	/** Zero frequency (`0 Hz`). */
	public static inline function zero():Frequency
		return new Frequency(0.0);

	/** Value in hertz (`Hz`). */
	public inline function toHz():Float
		return this;

	/** Value in kilohertz (`kHz`). */
	public inline function toKhz():Float
		return this * 1e-3;

	/** Value in megahertz (`MHz`). */
	public inline function toMhz():Float
		return this * 1e-6;

	/** Reciprocal period (`1 / frequency`). */
	public inline function period():Time
		return Time.s(1.0 / this);

	/** Absolute value of this frequency. */
	public inline function abs():Frequency
		return new Frequency(this.abs());

	/** Lesser of this frequency and `other`. */
	public inline function min(other:Frequency):Frequency
		return new Frequency(this.min(other.toHz()));

	/** Greater of this frequency and `other`. */
	public inline function max(other:Frequency):Frequency
		return new Frequency(this.max(other.toHz()));

	/** Clamp this frequency to `[lo, hi]`. */
	public inline function clamp(lo:Frequency, hi:Frequency):Frequency
		return new Frequency(this.clamp(lo.toHz(), hi.toHz()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Frequency, tolerance:Frequency):Bool
		return (this - other.toHz()).abs() <= tolerance.toHz();

	/** Whether this frequency is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI hertz. */
	public function toString():String
		return '${this}Hz';
}

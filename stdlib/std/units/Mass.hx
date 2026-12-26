package std.units;

import std.units.Dimensions.*;

/**
 * A physical mass stored in canonical SI kilograms (`kg`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Mass(Float) dimension Mass {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "mass";

	/** Canonical SI kilogram (`1 kg`). */
	unit kg = 1.0;

	/** Gram (`1e-3 kg`). */
	unit g = 1e-3;

	/** Milligram (`1e-6 kg`). */
	unit mg = 1e-6;

	/** Metric tonne (`1e3 kg`). */
	unit t = 1e3;

	inline function new(kilograms:Float)
		this = kilograms;

	/** Construct a mass from kilograms (`kg`). */
	public static inline function kg(value:Float):Mass
		return new Mass(value);

	/** Construct a mass from grams (`g`). */
	public static inline function g(value:Float):Mass
		return new Mass(value * 1e-3);

	/** Construct a mass from milligrams (`mg`). */
	public static inline function mg(value:Float):Mass
		return new Mass(value * 1e-6);

	/** Construct a mass from metric tonnes (`t`, `1000 kg`). */
	public static inline function tonnes(value:Float):Mass
		return new Mass(value * 1e3);

	/** Zero mass (`0 kg`). */
	public static inline function zero():Mass
		return new Mass(0.0);

	/** Value in kilograms (`kg`). */
	public inline function toKg():Float
		return this;

	/** Value in grams (`g`). */
	public inline function toG():Float
		return this * 1e3;

	/** Value in milligrams (`mg`). */
	public inline function toMg():Float
		return this * 1e6;

	/** Value in metric tonnes (`t`). */
	public inline function toTonnes():Float
		return this * 1e-3;

	/** Absolute value of this mass. */
	public inline function abs():Mass
		return new Mass(this.abs());

	/** Lesser of this mass and `other`. */
	public inline function min(other:Mass):Mass
		return new Mass(this.min(other.toKg()));

	/** Greater of this mass and `other`. */
	public inline function max(other:Mass):Mass
		return new Mass(this.max(other.toKg()));

	/** Clamp this mass to `[lo, hi]`. */
	public inline function clamp(lo:Mass, hi:Mass):Mass
		return new Mass(this.clamp(lo.toKg(), hi.toKg()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Mass, tolerance:Mass):Bool
		return (this - other.toKg()).abs() <= tolerance.toKg();

	/** Whether this mass is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI kilograms. */
	public function toString():String
		return '${this}kg';
}

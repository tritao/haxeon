package std.units;

import std.units.Dimensions.*;

/**
 * A physical force stored in canonical SI newtons (`N`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Force(Float) dimension Length * Mass * Time^-2 {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "force";

	/** Canonical SI newton (`1 N`). */
	unit N = 1.0;

	/** Millinewton (`1e-3 N`). */
	unit mN = 1e-3;

	/** Kilonewton (`1e3 N`). */
	unit kN = 1e3;

	inline function new(newtons:Float)
		this = newtons;

	/** Construct a force from newtons (`N`). */
	public static inline function n(value:Float):Force
		return new Force(value);

	/** Construct a force from newtons (`N`). */
	public static inline function newtons(value:Float):Force
		return new Force(value);

	/** Construct a force from millinewtons (`mN`). */
	public static inline function mn(value:Float):Force
		return new Force(value * 1e-3);

	/** Construct a force from kilonewtons (`kN`). */
	public static inline function kn(value:Float):Force
		return new Force(value * 1e3);

	/** Zero force (`0 N`). */
	public static inline function zero():Force
		return new Force(0.0);

	/** Value in newtons (`N`). */
	public inline function toN():Float
		return this;

	/** Value in millinewtons (`mN`). */
	public inline function toMn():Float
		return this * 1e3;

	/** Value in kilonewtons (`kN`). */
	public inline function toKn():Float
		return this * 1e-3;

	/** Absolute value of this force. */
	public inline function abs():Force
		return new Force(this.abs());

	/** Lesser of this force and `other`. */
	public inline function min(other:Force):Force
		return new Force(this.min(other.toN()));

	/** Greater of this force and `other`. */
	public inline function max(other:Force):Force
		return new Force(this.max(other.toN()));

	/** Clamp this force to `[lo, hi]`. */
	public inline function clamp(lo:Force, hi:Force):Force
		return new Force(this.clamp(lo.toN(), hi.toN()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Force, tolerance:Force):Bool
		return (this - other.toN()).abs() <= tolerance.toN();

	/** Whether this force is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI newtons. */
	public function toString():String
		return '${this}N';
}

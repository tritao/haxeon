package std.units;

import std.units.Dimensions.*;

/**
 * A rotational (torsional) stiffness stored in canonical SI newton-metres per radian (`Nm/rad`, dimension
 * `Torque / Angle = Length^2 * Mass * Time^-2 * Angle^-2`). Distinct from linear `Stiffness` (`N/m`). Zero-overhead
 * `abstract(Float)` with no implicit `Float` conversions; automatically satisfies `Equatable`, `Hashable`,
 * `Comparable`, `Flat`, and `Portable`.
 */
abstract RotationalStiffness(Float) dimension Torque / Angle {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "rotational_stiffness";

	/** Canonical SI newton-metre per radian (`1 Nm/rad`). */
	unit Nm_rad = 1.0;

	inline function new(newtonMetresPerRadian:Float)
		this = newtonMetresPerRadian;

	/** Construct a rotational stiffness from newton-metres per radian (`Nm/rad`). */
	public static inline function nmPerRad(value:Float):RotationalStiffness
		return new RotationalStiffness(value);

	/** Zero rotational stiffness (`0 Nm/rad`). */
	public static inline function zero():RotationalStiffness
		return new RotationalStiffness(0.0);

	/** Value in newton-metres per radian (`Nm/rad`). */
	public inline function toNmPerRad():Float
		return this;

	/** Absolute value of this rotational stiffness. */
	public inline function abs():RotationalStiffness
		return new RotationalStiffness(this.abs());

	/** Lesser of this rotational stiffness and `other`. */
	public inline function min(other:RotationalStiffness):RotationalStiffness
		return new RotationalStiffness(this.min(other.toNmPerRad()));

	/** Greater of this rotational stiffness and `other`. */
	public inline function max(other:RotationalStiffness):RotationalStiffness
		return new RotationalStiffness(this.max(other.toNmPerRad()));

	/** Clamp this rotational stiffness to `[lo, hi]`. */
	public inline function clamp(lo:RotationalStiffness, hi:RotationalStiffness):RotationalStiffness
		return new RotationalStiffness(this.clamp(lo.toNmPerRad(), hi.toNmPerRad()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:RotationalStiffness, tolerance:RotationalStiffness):Bool
		return (this - other.toNmPerRad()).abs() <= tolerance.toNmPerRad();

	/** Whether this rotational stiffness is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI newton-metres per radian. */
	public function toString():String
		return '${this}Nm/rad';
}

package std.units;

import std.units.Dimensions.*;

/**
 * A physical torque (moment of force) stored in canonical SI newton-metres per radian (`Nm = J/rad`, dimension
 * `Length^2 * Mass * Time^-2 * Angle^-1`). Keeping `Angle^-1` distinguishes torque from `Energy` (`J`) so
 * `Torque * AngularVelocity == Power`, `Torque * Angle == Energy`, `Torque / Angle == RotationalStiffness`, and
 * `Torque + Energy` is a compile-time error. Zero-overhead `abstract(Float)` with no implicit `Float` conversions;
 * automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Torque(Float) dimension Length^2 * Mass * Time^-2 * Angle^-1 {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "torque";

	/** Canonical SI newton-metre (`1 Nm`). */
	unit Nm = 1.0;

	/** Millinewton-metre (`1e-3 Nm`). */
	unit mNm = 1e-3;

	/** Newton-millimetre (`1e-3 Nm`). */
	unit Nmm = 1e-3;

	inline function new(newtonMetres:Float)
		this = newtonMetres;

	/** Construct a torque from newton-metres (`Nm`). */
	public static inline function nm(value:Float):Torque
		return new Torque(value);

	/** Construct a torque from millinewton-metres (`mNm`, `1e-3 Nm`). */
	public static inline function mnm(value:Float):Torque
		return new Torque(value * 1e-3);

	/** Construct a torque from newton-millimetres (`Nmm`, `1e-3 Nm`). */
	public static inline function nmm(value:Float):Torque
		return new Torque(value * 1e-3);

	/** Zero torque (`0 Nm`). */
	public static inline function zero():Torque
		return new Torque(0.0);

	/**
	 * Construct a torque from a perpendicular `force` applied at lever `arm` (`tau = r x F`). Explicit because linear
	 * work (`Force * Length`) yields `Energy` (`J`), whereas moment-arm torque has dimension `J/rad` (`Angle^-1`).
	 */
	public static inline function fromLever(force:Force, arm:Length):Torque
		return new Torque(force.toN() * arm.toM());

	/** Perpendicular force produced by this torque at lever `arm` (`F = tau / r`). */
	public inline function forceAtArm(arm:Length):Force
		return Force.n(this / arm.toM());

	/** Lever arm required to produce this torque with perpendicular `force` (`r = tau / F`). */
	public inline function armForForce(force:Force):Length
		return Length.m(this / force.toN());

	/** Value in newton-metres (`Nm`). */
	public inline function toNm():Float
		return this;

	/** Value in millinewton-metres (`mNm`). */
	public inline function toMnm():Float
		return this * 1e3;

	/** Value in newton-millimetres (`Nmm`). */
	public inline function toNmm():Float
		return this * 1e3;

	/** Absolute value of this torque. */
	public inline function abs():Torque
		return new Torque(this.abs());

	/** Lesser of this torque and `other`. */
	public inline function min(other:Torque):Torque
		return new Torque(this.min(other.toNm()));

	/** Greater of this torque and `other`. */
	public inline function max(other:Torque):Torque
		return new Torque(this.max(other.toNm()));

	/** Clamp this torque to `[lo, hi]`. */
	public inline function clamp(lo:Torque, hi:Torque):Torque
		return new Torque(this.clamp(lo.toNm(), hi.toNm()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Torque, tolerance:Torque):Bool
		return (this - other.toNm()).abs() <= tolerance.toNm();

	/** Whether this torque is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI newton-metres. */
	public function toString():String
		return '${this}Nm';
}

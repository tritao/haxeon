package std.units;

import std.units.Dimensions.*;

/**
 * An angular velocity stored in canonical SI radians per second (`rad/s`). Zero-overhead `abstract(Float)` with no
 * implicit `Float` conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract AngularVelocity(Float) dimension Angle * Time^-1 {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "angular_velocity";

	/** Canonical SI radian per second (`1 rad/s`). */
	unit rad_s = 1.0;

	/** Degree per second (`pi / 180 rad/s`). */
	unit deg_s = Math.PI / 180.0;

	/** Revolution per minute (`pi / 30 rad/s`). */
	unit rpm = Math.PI / 30.0;

	inline function new(radiansPerSecond:Float)
		this = radiansPerSecond;

	/** Construct an angular velocity from radians per second (`rad/s`). */
	public static inline function radPerSec(value:Float):AngularVelocity
		return new AngularVelocity(value);

	/** Construct an angular velocity from degrees per second (`deg/s`). */
	public static inline function degPerSec(value:Float):AngularVelocity
		return new AngularVelocity(value * (Math.PI / 180.0));

	/** Construct an angular velocity from revolutions per minute (`rpm`, `pi / 30 rad/s`). */
	public static inline function rpm(value:Float):AngularVelocity
		return new AngularVelocity(value * (Math.PI / 30.0));

	/** Zero angular velocity (`0 rad/s`). */
	public static inline function zero():AngularVelocity
		return new AngularVelocity(0.0);

	/** Value in radians per second (`rad/s`). */
	public inline function toRadPerSec():Float
		return this;

	/** Value in degrees per second (`deg/s`). */
	public inline function toDegPerSec():Float
		return this * (180.0 / Math.PI);

	/** Value in revolutions per minute (`rpm`). */
	public inline function toRpm():Float
		return this * (30.0 / Math.PI);

	/** Absolute value of this angular velocity. */
	public inline function abs():AngularVelocity
		return new AngularVelocity(this.abs());

	/** Lesser of this angular velocity and `other`. */
	public inline function min(other:AngularVelocity):AngularVelocity
		return new AngularVelocity(this.min(other.toRadPerSec()));

	/** Greater of this angular velocity and `other`. */
	public inline function max(other:AngularVelocity):AngularVelocity
		return new AngularVelocity(this.max(other.toRadPerSec()));

	/** Clamp this angular velocity to `[lo, hi]`. */
	public inline function clamp(lo:AngularVelocity, hi:AngularVelocity):AngularVelocity
		return new AngularVelocity(this.clamp(lo.toRadPerSec(), hi.toRadPerSec()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:AngularVelocity, tolerance:AngularVelocity):Bool
		return (this - other.toRadPerSec()).abs() <= tolerance.toRadPerSec();

	/** Whether this angular velocity is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI radians per second. */
	public function toString():String
		return '${this}rad/s';
}

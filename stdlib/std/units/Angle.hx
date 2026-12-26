package std.units;

/**
 * A plane angle stored in canonical SI radians (`rad`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Angle(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "angle";

	/** Canonical SI radian (`1 rad`). */
	unit rad = 1.0;

	/** Milliradian (`1e-3 rad`). */
	unit mrad = 1e-3;

	/** Degree (`pi / 180 rad`). */
	unit deg = Math.PI / 180.0;

	/** Full revolution (`2 * pi rad`). */
	unit rev = 2.0 * Math.PI;

	inline function new(radians:Float)
		this = radians;

	/** Construct an angle from radians (`rad`). */
	public static inline function rad(value:Float):Angle
		return new Angle(value);

	/** Construct an angle from milliradians (`mrad`). */
	public static inline function mrad(value:Float):Angle
		return new Angle(value * 1e-3);

	/** Construct an angle from degrees (`deg`). */
	public static inline function deg(value:Float):Angle
		return new Angle(value * (Math.PI / 180.0));

	/** Construct an angle from full revolutions (`rev`, `2*pi rad`). */
	public static inline function rev(value:Float):Angle
		return new Angle(value * (2.0 * Math.PI));

	/** Zero angle (`0 rad`). */
	public static inline function zero():Angle
		return new Angle(0.0);

	/** Inverse sine returning an `Angle` in `[-pi/2, pi/2]`. */
	public static inline function asin(value:Float):Angle
		return new Angle(Math.asin(value));

	/** Inverse cosine returning an `Angle` in `[0, pi]`. */
	public static inline function acos(value:Float):Angle
		return new Angle(Math.acos(value));

	/** Inverse tangent returning an `Angle` in `[-pi/2, pi/2]`. */
	public static inline function atan(value:Float):Angle
		return new Angle(Math.atan(value));

	/** Four-quadrant inverse tangent `atan2(y, x)` returning an `Angle` in `[-pi, pi]`. */
	public static inline function atan2(y:Float, x:Float):Angle
		return new Angle(Math.atan2(y, x));

	/** Value in radians (`rad`). */
	public inline function toRad():Float
		return this;

	/** Value in milliradians (`mrad`). */
	public inline function toMrad():Float
		return this * 1e3;

	/** Value in degrees (`deg`). */
	public inline function toDeg():Float
		return this * (180.0 / Math.PI);

	/** Value in full revolutions (`rev`). */
	public inline function toRev():Float
		return this / (2.0 * Math.PI);

	/** Sine of this angle. */
	public inline function sin():Float
		return Math.sin(this);

	/** Cosine of this angle. */
	public inline function cos():Float
		return Math.cos(this);

	/** Tangent of this angle. */
	public inline function tan():Float
		return Math.tan(this);

	/** Absolute value of this angle. */
	public inline function abs():Angle
		return new Angle(this.abs());

	/** Lesser of this angle and `other`. */
	public inline function min(other:Angle):Angle
		return new Angle(this.min(other.toRad()));

	/** Greater of this angle and `other`. */
	public inline function max(other:Angle):Angle
		return new Angle(this.max(other.toRad()));

	/** Clamp this angle to `[lo, hi]`. */
	public inline function clamp(lo:Angle, hi:Angle):Angle
		return new Angle(this.clamp(lo.toRad(), hi.toRad()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Angle, tolerance:Angle):Bool
		return (this - other.toRad()).abs() <= tolerance.toRad();

	/** Whether this angle is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI radians. */
	public function toString():String
		return '${this}rad';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Angle, b:Angle):Angle
		return new Angle(a.toRad() + b.toRad());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Angle, b:Angle):Angle
		return new Angle(a.toRad() - b.toRad());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Angle):Angle
		return new Angle(-a.toRad());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Angle, factor:Float):Angle
		return new Angle(a.toRad() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Angle):Angle
		return new Angle(factor * a.toRad());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Angle, factor:Int):Angle
		return new Angle(a.toRad() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Angle):Angle
		return new Angle(factor * a.toRad());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Angle, divisor:Float):Angle
		return new Angle(a.toRad() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Angle, divisor:Int):Angle
		return new Angle(a.toRad() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Angle, b:Angle):Float
		return a.toRad() / b.toRad();

	/** Compute `AngularVelocity` via `A / B` (`angularVelocity`). */
	@:op(A / B) @:pure public static inline function angularVelocity(angle:Angle, time:Time):AngularVelocity
		return AngularVelocity.radPerSec(angle.toRad() / time.toS());

	/** Compute `Time` via `A / B` (`rotationTime`). */
	@:op(A / B) @:pure public static inline function rotationTime(angle:Angle, speed:AngularVelocity):Time
		return Time.s(angle.toRad() / speed.toRadPerSec());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Angle, b:Angle):Bool
		return a.toRad() < b.toRad();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Angle, b:Angle):Bool
		return a.toRad() <= b.toRad();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Angle, b:Angle):Bool
		return a.toRad() > b.toRad();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Angle, b:Angle):Bool
		return a.toRad() >= b.toRad();
}

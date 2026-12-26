package std.units;

/**
 * A physical torque (moment of force) stored in canonical SI newton-metres (`Nm`). Zero-overhead `abstract(Float)` with
 * no implicit `Float` conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Torque(Float) {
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

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Torque, b:Torque):Torque
		return new Torque(a.toNm() + b.toNm());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Torque, b:Torque):Torque
		return new Torque(a.toNm() - b.toNm());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Torque):Torque
		return new Torque(-a.toNm());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Torque, factor:Float):Torque
		return new Torque(a.toNm() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Torque):Torque
		return new Torque(factor * a.toNm());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Torque, factor:Int):Torque
		return new Torque(a.toNm() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Torque):Torque
		return new Torque(factor * a.toNm());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Torque, divisor:Float):Torque
		return new Torque(a.toNm() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Torque, divisor:Int):Torque
		return new Torque(a.toNm() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Torque, b:Torque):Float
		return a.toNm() / b.toNm();

	/** Compute `Force` via `A / B` (`forceAtRadius`). */
	@:op(A / B) @:pure public static inline function forceAtRadius(torque:Torque, leverArm:Length):Force
		return Force.n(torque.toNm() / leverArm.toM());

	/** Compute `Length` via `A / B` (`leverArm`). */
	@:op(A / B) @:pure public static inline function leverArm(torque:Torque, force:Force):Length
		return Length.m(torque.toNm() / force.toN());

	/** Compute `Power` via `A * B` (`power`). */
	@:op(A * B) @:pure public static inline function power(torque:Torque, speed:AngularVelocity):Power
		return Power.watts(torque.toNm() * speed.toRadPerSec());

	/** Compute `Power` via `A * B` (`powerLeft`). */
	@:op(A * B) @:pure public static inline function powerLeft(speed:AngularVelocity, torque:Torque):Power
		return Power.watts(speed.toRadPerSec() * torque.toNm());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Torque, b:Torque):Bool
		return a.toNm() < b.toNm();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Torque, b:Torque):Bool
		return a.toNm() <= b.toNm();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Torque, b:Torque):Bool
		return a.toNm() > b.toNm();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Torque, b:Torque):Bool
		return a.toNm() >= b.toNm();
}

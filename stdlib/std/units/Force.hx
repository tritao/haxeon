package std.units;

/**
 * A physical force stored in canonical SI newtons (`N`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Force(Float) {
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

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Force, b:Force):Force
		return new Force(a.toN() + b.toN());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Force, b:Force):Force
		return new Force(a.toN() - b.toN());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Force):Force
		return new Force(-a.toN());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Force, factor:Float):Force
		return new Force(a.toN() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Force):Force
		return new Force(factor * a.toN());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Force, factor:Int):Force
		return new Force(a.toN() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Force):Force
		return new Force(factor * a.toN());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Force, divisor:Float):Force
		return new Force(a.toN() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Force, divisor:Int):Force
		return new Force(a.toN() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Force, b:Force):Float
		return a.toN() / b.toN();

	/** Compute `Torque` via `A * B` (`torque`). */
	@:op(A * B) @:pure public static inline function torque(force:Force, leverArm:Length):Torque
		return Torque.nm(force.toN() * leverArm.toM());

	/** Compute `Torque` via `A * B` (`torqueLeft`). */
	@:op(A * B) @:pure public static inline function torqueLeft(leverArm:Length, force:Force):Torque
		return Torque.nm(leverArm.toM() * force.toN());

	/** Compute `Power` via `A * B` (`power`). */
	@:op(A * B) @:pure public static inline function power(force:Force, speed:Speed):Power
		return Power.watts(force.toN() * speed.toMps());

	/** Compute `Power` via `A * B` (`powerLeft`). */
	@:op(A * B) @:pure public static inline function powerLeft(speed:Speed, force:Force):Power
		return Power.watts(speed.toMps() * force.toN());

	/** Compute `Pressure` via `A / B` (`pressure`). */
	@:op(A / B) @:pure public static inline function pressure(force:Force, area:Area):Pressure
		return Pressure.pa(force.toN() / area.toM2());

	/** Compute `Area` via `A / B` (`areaForPressure`). */
	@:op(A / B) @:pure public static inline function areaForPressure(force:Force, pressure:Pressure):Area
		return Area.m2(force.toN() / pressure.toPa());

	/** Compute `Stiffness` via `A / B` (`stiffness`). */
	@:op(A / B) @:pure public static inline function stiffness(force:Force, deflection:Length):Stiffness
		return Stiffness.nPerM(force.toN() / deflection.toM());

	/** Compute `Length` via `A / B` (`deflection`). */
	@:op(A / B) @:pure public static inline function deflection(force:Force, stiffness:Stiffness):Length
		return Length.m(force.toN() / stiffness.toNPerM());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Force, b:Force):Bool
		return a.toN() < b.toN();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Force, b:Force):Bool
		return a.toN() <= b.toN();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Force, b:Force):Bool
		return a.toN() > b.toN();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Force, b:Force):Bool
		return a.toN() >= b.toN();
}

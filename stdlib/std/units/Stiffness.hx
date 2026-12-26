package std.units;

/**
 * A linear stiffness (spring rate) stored in canonical SI newtons per metre (`N/m`). Zero-overhead `abstract(Float)`
 * with no implicit `Float` conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and
 * `Portable`.
 */
abstract Stiffness(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "stiffness";

	/** Canonical SI newton per metre (`1 N/m`). */
	unit N_m = 1.0;

	/** Newton per millimetre (`1e3 N/m`). */
	unit N_mm = 1e3;

	/** Kilonewton per metre (`1e3 N/m`). */
	unit kN_m = 1e3;

	inline function new(newtonsPerMetre:Float)
		this = newtonsPerMetre;

	/** Construct a linear stiffness from newtons per metre (`N/m`). */
	public static inline function nPerM(value:Float):Stiffness
		return new Stiffness(value);

	/** Construct a linear stiffness from newtons per millimetre (`N/mm`, `1000 N/m`). */
	public static inline function nPerMm(value:Float):Stiffness
		return new Stiffness(value * 1e3);

	/** Construct a linear stiffness from kilonewtons per metre (`kN/m`, `1000 N/m`). */
	public static inline function knPerM(value:Float):Stiffness
		return new Stiffness(value * 1e3);

	/** Zero stiffness (`0 N/m`). */
	public static inline function zero():Stiffness
		return new Stiffness(0.0);

	/** Value in newtons per metre (`N/m`). */
	public inline function toNPerM():Float
		return this;

	/** Value in newtons per millimetre (`N/mm`). */
	public inline function toNPerMm():Float
		return this * 1e-3;

	/** Value in kilonewtons per metre (`kN/m`). */
	public inline function toKnPerM():Float
		return this * 1e-3;

	/** Absolute value of this stiffness. */
	public inline function abs():Stiffness
		return new Stiffness(this.abs());

	/** Lesser of this stiffness and `other`. */
	public inline function min(other:Stiffness):Stiffness
		return new Stiffness(this.min(other.toNPerM()));

	/** Greater of this stiffness and `other`. */
	public inline function max(other:Stiffness):Stiffness
		return new Stiffness(this.max(other.toNPerM()));

	/** Clamp this stiffness to `[lo, hi]`. */
	public inline function clamp(lo:Stiffness, hi:Stiffness):Stiffness
		return new Stiffness(this.clamp(lo.toNPerM(), hi.toNPerM()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Stiffness, tolerance:Stiffness):Bool
		return (this - other.toNPerM()).abs() <= tolerance.toNPerM();

	/** Whether this stiffness is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI newtons per metre. */
	public function toString():String
		return '${this}N/m';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Stiffness, b:Stiffness):Stiffness
		return new Stiffness(a.toNPerM() + b.toNPerM());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Stiffness, b:Stiffness):Stiffness
		return new Stiffness(a.toNPerM() - b.toNPerM());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Stiffness):Stiffness
		return new Stiffness(-a.toNPerM());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Stiffness, factor:Float):Stiffness
		return new Stiffness(a.toNPerM() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Stiffness):Stiffness
		return new Stiffness(factor * a.toNPerM());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Stiffness, factor:Int):Stiffness
		return new Stiffness(a.toNPerM() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Stiffness):Stiffness
		return new Stiffness(factor * a.toNPerM());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Stiffness, divisor:Float):Stiffness
		return new Stiffness(a.toNPerM() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Stiffness, divisor:Int):Stiffness
		return new Stiffness(a.toNPerM() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Stiffness, b:Stiffness):Float
		return a.toNPerM() / b.toNPerM();

	/** Compute `Force` via `A * B` (`force`). */
	@:op(A * B) @:pure public static inline function force(stiffness:Stiffness, deflection:Length):Force
		return Force.n(stiffness.toNPerM() * deflection.toM());

	/** Compute `Force` via `A * B` (`forceLeft`). */
	@:op(A * B) @:pure public static inline function forceLeft(deflection:Length, stiffness:Stiffness):Force
		return Force.n(deflection.toM() * stiffness.toNPerM());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Stiffness, b:Stiffness):Bool
		return a.toNPerM() < b.toNPerM();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Stiffness, b:Stiffness):Bool
		return a.toNPerM() <= b.toNPerM();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Stiffness, b:Stiffness):Bool
		return a.toNPerM() > b.toNPerM();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Stiffness, b:Stiffness):Bool
		return a.toNPerM() >= b.toNPerM();
}

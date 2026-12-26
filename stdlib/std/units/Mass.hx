package std.units;

/**
 * A physical mass stored in canonical SI kilograms (`kg`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Mass(Float) {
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

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Mass, b:Mass):Mass
		return new Mass(a.toKg() + b.toKg());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Mass, b:Mass):Mass
		return new Mass(a.toKg() - b.toKg());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Mass):Mass
		return new Mass(-a.toKg());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Mass, factor:Float):Mass
		return new Mass(a.toKg() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Mass):Mass
		return new Mass(factor * a.toKg());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Mass, factor:Int):Mass
		return new Mass(a.toKg() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Mass):Mass
		return new Mass(factor * a.toKg());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Mass, divisor:Float):Mass
		return new Mass(a.toKg() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Mass, divisor:Int):Mass
		return new Mass(a.toKg() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Mass, b:Mass):Float
		return a.toKg() / b.toKg();

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Mass, b:Mass):Bool
		return a.toKg() < b.toKg();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Mass, b:Mass):Bool
		return a.toKg() <= b.toKg();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Mass, b:Mass):Bool
		return a.toKg() > b.toKg();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Mass, b:Mass):Bool
		return a.toKg() >= b.toKg();
}

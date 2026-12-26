package std.units;

/**
 * A physical pressure or stress stored in canonical SI pascals (`Pa`). Zero-overhead `abstract(Float)` with no implicit
 * `Float` conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Pressure(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "pressure";

	/** Canonical SI pascal (`1 Pa`). */
	unit Pa = 1.0;

	/** Kilopascal (`1e3 Pa`). */
	unit kPa = 1e3;

	/** Megapascal (`1e6 Pa`). */
	unit MPa = 1e6;

	/** Gigapascal (`1e9 Pa`). */
	unit GPa = 1e9;

	/** Bar (`1e5 Pa`). */
	unit bar = 1e5;

	inline function new(pascals:Float)
		this = pascals;

	/** Construct a pressure from pascals (`Pa`). */
	public static inline function pa(value:Float):Pressure
		return new Pressure(value);

	/** Construct a pressure from kilopascals (`kPa`). */
	public static inline function kpa(value:Float):Pressure
		return new Pressure(value * 1e3);

	/** Construct a pressure or stress from megapascals (`MPa`). */
	public static inline function mpa(value:Float):Pressure
		return new Pressure(value * 1e6);

	/** Construct a stress or modulus from gigapascals (`GPa`). */
	public static inline function gpa(value:Float):Pressure
		return new Pressure(value * 1e9);

	/** Construct a pressure from bar (`1e5 Pa`). */
	public static inline function bar(value:Float):Pressure
		return new Pressure(value * 1e5);

	/** Zero pressure (`0 Pa`). */
	public static inline function zero():Pressure
		return new Pressure(0.0);

	/** Value in pascals (`Pa`). */
	public inline function toPa():Float
		return this;

	/** Value in kilopascals (`kPa`). */
	public inline function toKpa():Float
		return this * 1e-3;

	/** Value in megapascals (`MPa`). */
	public inline function toMpa():Float
		return this * 1e-6;

	/** Value in gigapascals (`GPa`). */
	public inline function toGpa():Float
		return this * 1e-9;

	/** Value in bar (`1e5 Pa`). */
	public inline function toBar():Float
		return this * 1e-5;

	/** Absolute value of this pressure. */
	public inline function abs():Pressure
		return new Pressure(this.abs());

	/** Lesser of this pressure and `other`. */
	public inline function min(other:Pressure):Pressure
		return new Pressure(this.min(other.toPa()));

	/** Greater of this pressure and `other`. */
	public inline function max(other:Pressure):Pressure
		return new Pressure(this.max(other.toPa()));

	/** Clamp this pressure to `[lo, hi]`. */
	public inline function clamp(lo:Pressure, hi:Pressure):Pressure
		return new Pressure(this.clamp(lo.toPa(), hi.toPa()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Pressure, tolerance:Pressure):Bool
		return (this - other.toPa()).abs() <= tolerance.toPa();

	/** Whether this pressure is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI pascals. */
	public function toString():String
		return '${this}Pa';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Pressure, b:Pressure):Pressure
		return new Pressure(a.toPa() + b.toPa());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Pressure, b:Pressure):Pressure
		return new Pressure(a.toPa() - b.toPa());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Pressure):Pressure
		return new Pressure(-a.toPa());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Pressure, factor:Float):Pressure
		return new Pressure(a.toPa() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Pressure):Pressure
		return new Pressure(factor * a.toPa());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Pressure, factor:Int):Pressure
		return new Pressure(a.toPa() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Pressure):Pressure
		return new Pressure(factor * a.toPa());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Pressure, divisor:Float):Pressure
		return new Pressure(a.toPa() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Pressure, divisor:Int):Pressure
		return new Pressure(a.toPa() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Pressure, b:Pressure):Float
		return a.toPa() / b.toPa();

	/** Compute `Force` via `A * B` (`forceOnArea`). */
	@:op(A * B) @:pure public static inline function forceOnArea(pressure:Pressure, area:Area):Force
		return Force.n(pressure.toPa() * area.toM2());

	/** Compute `Force` via `A * B` (`forceOnAreaLeft`). */
	@:op(A * B) @:pure public static inline function forceOnAreaLeft(area:Area, pressure:Pressure):Force
		return Force.n(area.toM2() * pressure.toPa());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Pressure, b:Pressure):Bool
		return a.toPa() < b.toPa();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Pressure, b:Pressure):Bool
		return a.toPa() <= b.toPa();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Pressure, b:Pressure):Bool
		return a.toPa() > b.toPa();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Pressure, b:Pressure):Bool
		return a.toPa() >= b.toPa();
}

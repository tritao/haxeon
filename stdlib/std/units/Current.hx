package std.units;

/**
 * An electrical current stored in canonical SI amperes (`A`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Current(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "current";

	/** Canonical SI ampere (`1 A`). */
	unit A = 1.0;

	/** Milliampere (`1e-3 A`). */
	unit mA = 1e-3;

	/** Microampere (`1e-6 A`). */
	unit uA = 1e-6;

	inline function new(amperes:Float)
		this = amperes;

	/** Construct a current from amperes (`A`). */
	public static inline function amps(value:Float):Current
		return new Current(value);

	/** Construct a current from amperes (`A`). */
	public static inline function a(value:Float):Current
		return new Current(value);

	/** Construct a current from milliamperes (`mA`). */
	public static inline function ma(value:Float):Current
		return new Current(value * 1e-3);

	/** Construct a current from microamperes (`uA`). */
	public static inline function ua(value:Float):Current
		return new Current(value * 1e-6);

	/** Zero current (`0 A`). */
	public static inline function zero():Current
		return new Current(0.0);

	/** Value in amperes (`A`). */
	public inline function toAmps():Float
		return this;

	/** Value in amperes (`A`). */
	public inline function toA():Float
		return this;

	/** Value in milliamperes (`mA`). */
	public inline function toMa():Float
		return this * 1e3;

	/** Value in microamperes (`uA`). */
	public inline function toUa():Float
		return this * 1e6;

	/** Absolute value of this current. */
	public inline function abs():Current
		return new Current(this.abs());

	/** Lesser of this current and `other`. */
	public inline function min(other:Current):Current
		return new Current(this.min(other.toAmps()));

	/** Greater of this current and `other`. */
	public inline function max(other:Current):Current
		return new Current(this.max(other.toAmps()));

	/** Clamp this current to `[lo, hi]`. */
	public inline function clamp(lo:Current, hi:Current):Current
		return new Current(this.clamp(lo.toAmps(), hi.toAmps()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Current, tolerance:Current):Bool
		return (this - other.toAmps()).abs() <= tolerance.toAmps();

	/** Whether this current is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI amperes. */
	public function toString():String
		return '${this}A';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Current, b:Current):Current
		return new Current(a.toAmps() + b.toAmps());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Current, b:Current):Current
		return new Current(a.toAmps() - b.toAmps());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Current):Current
		return new Current(-a.toAmps());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Current, factor:Float):Current
		return new Current(a.toAmps() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Current):Current
		return new Current(factor * a.toAmps());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Current, factor:Int):Current
		return new Current(a.toAmps() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Current):Current
		return new Current(factor * a.toAmps());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Current, divisor:Float):Current
		return new Current(a.toAmps() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Current, divisor:Int):Current
		return new Current(a.toAmps() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Current, b:Current):Float
		return a.toAmps() / b.toAmps();

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Current, b:Current):Bool
		return a.toAmps() < b.toAmps();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Current, b:Current):Bool
		return a.toAmps() <= b.toAmps();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Current, b:Current):Bool
		return a.toAmps() > b.toAmps();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Current, b:Current):Bool
		return a.toAmps() >= b.toAmps();
}

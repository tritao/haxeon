package std.units;

/**
 * A physical length stored in canonical SI metres (`m`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Length(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "length";

	/** Canonical SI metre (`1 m`). */
	unit m = 1.0;

	/** Centimetre (`1e-2 m`). */
	unit cm = 1e-2;

	/** Millimetre (`1e-3 m`). */
	unit mm = 1e-3;

	/** Micrometre (`1e-6 m`). */
	unit um = 1e-6;

	/** Kilometre (`1e3 m`). */
	unit km = 1e3;

	/** International inch (`0.0254 m`). */
	unit in = 0.0254;

	/** International foot (`0.3048 m`). */
	unit ft = 0.3048;

	inline function new(metres:Float)
		this = metres;

	/** Construct a length from metres (`m`). */
	public static inline function m(value:Float):Length
		return new Length(value);

	/** Construct a length from centimetres (`cm`). */
	public static inline function cm(value:Float):Length
		return new Length(value * 1e-2);

	/** Construct a length from millimetres (`mm`). */
	public static inline function mm(value:Float):Length
		return new Length(value * 1e-3);

	/** Construct a length from micrometres (`um`). */
	public static inline function um(value:Float):Length
		return new Length(value * 1e-6);

	/** Construct a length from kilometres (`km`). */
	public static inline function km(value:Float):Length
		return new Length(value * 1e3);

	/** Construct a length from international inches (`in`, exact `0.0254 m`). */
	public static inline function inches(value:Float):Length
		return new Length(value * 0.0254);

	/** Construct a length from international feet (`ft`, exact `0.3048 m`). */
	public static inline function feet(value:Float):Length
		return new Length(value * 0.3048);

	/** Zero length (`0 m`). */
	public static inline function zero():Length
		return new Length(0.0);

	/** Value in metres (`m`). */
	public inline function toM():Float
		return this;

	/** Value in centimetres (`cm`). */
	public inline function toCm():Float
		return this * 1e2;

	/** Value in millimetres (`mm`). */
	public inline function toMm():Float
		return this * 1e3;

	/** Value in micrometres (`um`). */
	public inline function toUm():Float
		return this * 1e6;

	/** Value in kilometres (`km`). */
	public inline function toKm():Float
		return this * 1e-3;

	/** Value in international inches (`in`). */
	public inline function toInches():Float
		return this / 0.0254;

	/** Value in international feet (`ft`). */
	public inline function toFeet():Float
		return this / 0.3048;

	/** Absolute value of this length. */
	public inline function abs():Length
		return new Length(this.abs());

	/** Lesser of this length and `other`. */
	public inline function min(other:Length):Length
		return new Length(this.min(other.toM()));

	/** Greater of this length and `other`. */
	public inline function max(other:Length):Length
		return new Length(this.max(other.toM()));

	/** Clamp this length to `[lo, hi]`. */
	public inline function clamp(lo:Length, hi:Length):Length
		return new Length(this.clamp(lo.toM(), hi.toM()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Length, tolerance:Length):Bool
		return (this - other.toM()).abs() <= tolerance.toM();

	/** Whether this length is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI metres. */
	public function toString():String
		return '${this}m';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Length, b:Length):Length
		return new Length(a.toM() + b.toM());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Length, b:Length):Length
		return new Length(a.toM() - b.toM());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Length):Length
		return new Length(-a.toM());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Length, factor:Float):Length
		return new Length(a.toM() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Length):Length
		return new Length(factor * a.toM());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Length, factor:Int):Length
		return new Length(a.toM() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Length):Length
		return new Length(factor * a.toM());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Length, divisor:Float):Length
		return new Length(a.toM() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Length, divisor:Int):Length
		return new Length(a.toM() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Length, b:Length):Float
		return a.toM() / b.toM();

	/** Compute `Area` via `A * B` (`area`). */
	@:op(A * B) @:pure public static inline function area(a:Length, b:Length):Area
		return Area.m2(a.toM() * b.toM());

	/** Compute `Speed` via `A / B` (`speed`). */
	@:op(A / B) @:pure public static inline function speed(distance:Length, time:Time):Speed
		return Speed.mps(distance.toM() / time.toS());

	/** Compute `Time` via `A / B` (`travelTime`). */
	@:op(A / B) @:pure public static inline function travelTime(distance:Length, velocity:Speed):Time
		return Time.s(distance.toM() / velocity.toMps());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Length, b:Length):Bool
		return a.toM() < b.toM();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Length, b:Length):Bool
		return a.toM() <= b.toM();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Length, b:Length):Bool
		return a.toM() > b.toM();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Length, b:Length):Bool
		return a.toM() >= b.toM();
}

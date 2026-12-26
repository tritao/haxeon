package std.units;

/**
 * A physical length stored in canonical SI metres (`m`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Length(Float) {
	public static inline final DIMENSION:String = "length";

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

	@:op(A + B) @:pure public static inline function add(a:Length, b:Length):Length
		return new Length(a.toM() + b.toM());

	@:op(A - B) @:pure public static inline function subtract(a:Length, b:Length):Length
		return new Length(a.toM() - b.toM());

	@:op(-A) @:pure public static inline function negate(a:Length):Length
		return new Length(-a.toM());

	@:op(A * B) @:pure public static inline function scale(a:Length, factor:Float):Length
		return new Length(a.toM() * factor);

	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Length):Length
		return new Length(factor * a.toM());

	@:op(A * B) @:pure public static inline function scaleInt(a:Length, factor:Int):Length
		return new Length(a.toM() * factor);

	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Length):Length
		return new Length(factor * a.toM());

	@:op(A / B) @:pure public static inline function divideScalar(a:Length, divisor:Float):Length
		return new Length(a.toM() / divisor);

	@:op(A / B) @:pure public static inline function divideInt(a:Length, divisor:Int):Length
		return new Length(a.toM() / divisor);

	@:op(A / B) @:pure public static inline function ratio(a:Length, b:Length):Float
		return a.toM() / b.toM();

	@:op(A * B) @:pure public static inline function area(a:Length, b:Length):Area
		return Area.m2(a.toM() * b.toM());

	@:op(A / B) @:pure public static inline function speed(distance:Length, time:Time):Speed
		return Speed.mps(distance.toM() / time.toS());

	@:op(A / B) @:pure public static inline function travelTime(distance:Length, velocity:Speed):Time
		return Time.s(distance.toM() / velocity.toMps());

	@:op(A < B) @:pure public static inline function less(a:Length, b:Length):Bool
		return a.toM() < b.toM();

	@:op(A <= B) @:pure public static inline function lessEqual(a:Length, b:Length):Bool
		return a.toM() <= b.toM();

	@:op(A > B) @:pure public static inline function greater(a:Length, b:Length):Bool
		return a.toM() > b.toM();

	@:op(A >= B) @:pure public static inline function greaterEqual(a:Length, b:Length):Bool
		return a.toM() >= b.toM();
}

package std.units;

/**
 * A physical area stored in canonical SI square metres (`m2`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Area(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "area";

	/** Canonical SI square metre (`1 m2`). */
	unit m2 = 1.0;

	/** Square centimetre (`1e-4 m2`). */
	unit cm2 = 1e-4;

	/** Square millimetre (`1e-6 m2`). */
	unit mm2 = 1e-6;

	/** Square inch (`0.0254^2 m2`). */
	unit in2 = 0.0254 * 0.0254;

	/** Square foot (`0.3048^2 m2`). */
	unit ft2 = 0.3048 * 0.3048;

	inline function new(squareMetres:Float)
		this = squareMetres;

	/** Construct an area from square metres (`m2`). */
	public static inline function m2(value:Float):Area
		return new Area(value);

	/** Construct an area from square centimetres (`cm2`). */
	public static inline function cm2(value:Float):Area
		return new Area(value * 1e-4);

	/** Construct an area from square millimetres (`mm2`). */
	public static inline function mm2(value:Float):Area
		return new Area(value * 1e-6);

	/** Construct an area from square inches (`in2`). */
	public static inline function in2(value:Float):Area
		return new Area(value * (0.0254 * 0.0254));

	/** Construct an area from square feet (`ft2`). */
	public static inline function ft2(value:Float):Area
		return new Area(value * (0.3048 * 0.3048));

	/** Zero area (`0 m2`). */
	public static inline function zero():Area
		return new Area(0.0);

	/** Value in square metres (`m2`). */
	public inline function toM2():Float
		return this;

	/** Value in square centimetres (`cm2`). */
	public inline function toCm2():Float
		return this * 1e4;

	/** Value in square millimetres (`mm2`). */
	public inline function toMm2():Float
		return this * 1e6;

	/** Value in square inches (`in2`). */
	public inline function toIn2():Float
		return this / (0.0254 * 0.0254);

	/** Value in square feet (`ft2`). */
	public inline function toFt2():Float
		return this / (0.3048 * 0.3048);

	/** Side length of a square with this area (`sqrt(area)`). */
	public inline function sqrt():Length
		return Length.m(this.sqrt());

	/** Absolute value of this area. */
	public inline function abs():Area
		return new Area(this.abs());

	/** Lesser of this area and `other`. */
	public inline function min(other:Area):Area
		return new Area(this.min(other.toM2()));

	/** Greater of this area and `other`. */
	public inline function max(other:Area):Area
		return new Area(this.max(other.toM2()));

	/** Clamp this area to `[lo, hi]`. */
	public inline function clamp(lo:Area, hi:Area):Area
		return new Area(this.clamp(lo.toM2(), hi.toM2()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Area, tolerance:Area):Bool
		return (this - other.toM2()).abs() <= tolerance.toM2();

	/** Whether this area is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI square metres. */
	public function toString():String
		return '${this}m2';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Area, b:Area):Area
		return new Area(a.toM2() + b.toM2());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Area, b:Area):Area
		return new Area(a.toM2() - b.toM2());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Area):Area
		return new Area(-a.toM2());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Area, factor:Float):Area
		return new Area(a.toM2() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Area):Area
		return new Area(factor * a.toM2());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Area, factor:Int):Area
		return new Area(a.toM2() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Area):Area
		return new Area(factor * a.toM2());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Area, divisor:Float):Area
		return new Area(a.toM2() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Area, divisor:Int):Area
		return new Area(a.toM2() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Area, b:Area):Float
		return a.toM2() / b.toM2();

	/** Compute `Length` via `A / B` (`divideLength`). */
	@:op(A / B) @:pure public static inline function divideLength(area:Area, length:Length):Length
		return Length.m(area.toM2() / length.toM());

	/** Compute `Volume` via `A * B` (`extrude`). */
	@:op(A * B) @:pure public static inline function extrude(area:Area, length:Length):Volume
		return Volume.m3(area.toM2() * length.toM());

	/** Compute `Volume` via `A * B` (`extrudeLeft`). */
	@:op(A * B) @:pure public static inline function extrudeLeft(length:Length, area:Area):Volume
		return Volume.m3(length.toM() * area.toM2());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Area, b:Area):Bool
		return a.toM2() < b.toM2();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Area, b:Area):Bool
		return a.toM2() <= b.toM2();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Area, b:Area):Bool
		return a.toM2() > b.toM2();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Area, b:Area):Bool
		return a.toM2() >= b.toM2();
}

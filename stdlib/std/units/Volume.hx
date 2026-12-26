package std.units;

import std.units.Dimensions.*;

/**
 * A physical volume stored in canonical SI cubic metres (`m3`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Volume(Float) dimension Length^3 {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "volume";

	/** Canonical SI cubic metre (`1 m3`). */
	unit m3 = 1.0;

	/** Cubic centimetre (`1e-6 m3`). */
	unit cm3 = 1e-6;

	/** Cubic millimetre (`1e-9 m3`). */
	unit mm3 = 1e-9;

	/** Litre (`1e-3 m3`). */
	unit L = 1e-3;

	/** Cubic inch (`0.0254^3 m3`). */
	unit in3 = 0.0254 * 0.0254 * 0.0254;

	/** Cubic foot (`0.3048^3 m3`). */
	unit ft3 = 0.3048 * 0.3048 * 0.3048;

	inline function new(cubicMetres:Float)
		this = cubicMetres;

	/** Construct a volume from cubic metres (`m3`). */
	public static inline function m3(value:Float):Volume
		return new Volume(value);

	/** Construct a volume from cubic centimetres (`cm3` / `mL`). */
	public static inline function cm3(value:Float):Volume
		return new Volume(value * 1e-6);

	/** Construct a volume from cubic millimetres (`mm3`). */
	public static inline function mm3(value:Float):Volume
		return new Volume(value * 1e-9);

	/** Construct a volume from litres (`L`, `1e-3 m3`). */
	public static inline function litres(value:Float):Volume
		return new Volume(value * 1e-3);

	/** Construct a volume from cubic inches (`in3`). */
	public static inline function in3(value:Float):Volume
		return new Volume(value * (0.0254 * 0.0254 * 0.0254));

	/** Construct a volume from cubic feet (`ft3`). */
	public static inline function ft3(value:Float):Volume
		return new Volume(value * (0.3048 * 0.3048 * 0.3048));

	/** Zero volume (`0 m3`). */
	public static inline function zero():Volume
		return new Volume(0.0);

	/** Value in cubic metres (`m3`). */
	public inline function toM3():Float
		return this;

	/** Value in cubic centimetres (`cm3`). */
	public inline function toCm3():Float
		return this * 1e6;

	/** Value in cubic millimetres (`mm3`). */
	public inline function toMm3():Float
		return this * 1e9;

	/** Value in litres (`L`). */
	public inline function toLitres():Float
		return this * 1e3;

	/** Value in cubic inches (`in3`). */
	public inline function toIn3():Float
		return this / (0.0254 * 0.0254 * 0.0254);

	/** Value in cubic feet (`ft3`). */
	public inline function toFt3():Float
		return this / (0.3048 * 0.3048 * 0.3048);

	/** Absolute value of this volume. */
	public inline function abs():Volume
		return new Volume(this.abs());

	/** Lesser of this volume and `other`. */
	public inline function min(other:Volume):Volume
		return new Volume(this.min(other.toM3()));

	/** Greater of this volume and `other`. */
	public inline function max(other:Volume):Volume
		return new Volume(this.max(other.toM3()));

	/** Clamp this volume to `[lo, hi]`. */
	public inline function clamp(lo:Volume, hi:Volume):Volume
		return new Volume(this.clamp(lo.toM3(), hi.toM3()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Volume, tolerance:Volume):Bool
		return (this - other.toM3()).abs() <= tolerance.toM3();

	/** Whether this volume is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI cubic metres. */
	public function toString():String
		return '${this}m3';
}

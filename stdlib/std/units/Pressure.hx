package std.units;

import std.units.Dimensions.*;

/**
 * A physical pressure or stress stored in canonical SI pascals (`Pa`). Zero-overhead `abstract(Float)` with no implicit
 * `Float` conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Pressure(Float) dimension Length^-1 * Mass * Time^-2 {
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
}

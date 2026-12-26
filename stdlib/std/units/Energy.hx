package std.units;

import std.units.Dimensions.*;

/**
 * A physical energy or work stored in canonical SI joules (`J = N*m = kg*m^2/s^2`). Distinct from `Torque` (`J/rad`,
 * which carries `Angle^-1`). Zero-overhead `abstract(Float)` with no implicit `Float` conversions; automatically
 * satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Energy(Float) dimension Length^2 * Mass * Time^-2 {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "energy";

	/** Canonical SI joule (`1 J`). */
	unit J = 1.0;

	/** Millijoule (`1e-3 J`). */
	unit mJ = 1e-3;

	/** Kilojoule (`1e3 J`). */
	unit kJ = 1e3;

	/** Megajoule (`1e6 J`). */
	unit MJ = 1e6;

	/** Watt-hour (`3600 J`). */
	unit Wh = 3600.0;

	/** Kilowatt-hour (`3.6e6 J`). */
	unit kWh = 3.6e6;

	inline function new(joules:Float)
		this = joules;

	/** Construct an energy from joules (`J`). */
	public static inline function j(value:Float):Energy
		return new Energy(value);

	/** Construct an energy from joules (`J`). */
	public static inline function joules(value:Float):Energy
		return new Energy(value);

	/** Construct an energy from millijoules (`mJ`). */
	public static inline function mj(value:Float):Energy
		return new Energy(value * 1e-3);

	/** Construct an energy from kilojoules (`kJ`). */
	public static inline function kj(value:Float):Energy
		return new Energy(value * 1e3);

	/** Construct an energy from megajoules (`MJ`). */
	public static inline function megajoules(value:Float):Energy
		return new Energy(value * 1e6);

	/** Construct an energy from watt-hours (`Wh`, `3600 J`). */
	public static inline function wh(value:Float):Energy
		return new Energy(value * 3600.0);

	/** Construct an energy from kilowatt-hours (`kWh`, `3.6e6 J`). */
	public static inline function kwh(value:Float):Energy
		return new Energy(value * 3.6e6);

	/** Zero energy (`0 J`). */
	public static inline function zero():Energy
		return new Energy(0.0);

	/** Value in joules (`J`). */
	public inline function toJ():Float
		return this;

	/** Value in joules (`J`). */
	public inline function toJoules():Float
		return this;

	/** Value in millijoules (`mJ`). */
	public inline function toMj():Float
		return this * 1e3;

	/** Value in kilojoules (`kJ`). */
	public inline function toKj():Float
		return this * 1e-3;

	/** Value in megajoules (`MJ`). */
	public inline function toMegajoules():Float
		return this * 1e-6;

	/** Value in watt-hours (`Wh`). */
	public inline function toWh():Float
		return this / 3600.0;

	/** Value in kilowatt-hours (`kWh`). */
	public inline function toKwh():Float
		return this / 3.6e6;

	/** Absolute value of this energy. */
	public inline function abs():Energy
		return new Energy(this.abs());

	/** Lesser of this energy and `other`. */
	public inline function min(other:Energy):Energy
		return new Energy(this.min(other.toJ()));

	/** Greater of this energy and `other`. */
	public inline function max(other:Energy):Energy
		return new Energy(this.max(other.toJ()));

	/** Clamp this energy to `[lo, hi]`. */
	public inline function clamp(lo:Energy, hi:Energy):Energy
		return new Energy(this.clamp(lo.toJ(), hi.toJ()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Energy, tolerance:Energy):Bool
		return (this - other.toJ()).abs() <= tolerance.toJ();

	/** Whether this energy is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI joules. */
	public function toString():String
		return '${this}J';
}

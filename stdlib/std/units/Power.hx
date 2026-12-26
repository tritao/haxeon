package std.units;

/**
 * A physical power stored in canonical SI watts (`W`). Zero-overhead `abstract(Float)` with no implicit `Float`
 * conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Power(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "power";

	/** Canonical SI watt (`1 W`). */
	unit W = 1.0;

	/** Milliwatt (`1e-3 W`). */
	unit mW = 1e-3;

	/** Kilowatt (`1e3 W`). */
	unit kW = 1e3;

	/** Megawatt (`1e6 W`). */
	unit MW = 1e6;

	inline function new(watts:Float)
		this = watts;

	/** Construct a power from watts (`W`). */
	public static inline function watts(value:Float):Power
		return new Power(value);

	/** Construct a power from watts (`W`). */
	public static inline function w(value:Float):Power
		return new Power(value);

	/** Construct a power from milliwatts (`mW`). */
	public static inline function mw(value:Float):Power
		return new Power(value * 1e-3);

	/** Construct a power from kilowatts (`kW`). */
	public static inline function kw(value:Float):Power
		return new Power(value * 1e3);

	/** Construct a power from megawatts (`MW`). */
	public static inline function megawatts(value:Float):Power
		return new Power(value * 1e6);

	/** Zero power (`0 W`). */
	public static inline function zero():Power
		return new Power(0.0);

	/** Value in watts (`W`). */
	public inline function toWatts():Float
		return this;

	/** Value in watts (`W`). */
	public inline function toW():Float
		return this;

	/** Value in milliwatts (`mW`). */
	public inline function toMw():Float
		return this * 1e3;

	/** Value in kilowatts (`kW`). */
	public inline function toKw():Float
		return this * 1e-3;

	/** Value in megawatts (`MW`). */
	public inline function toMegawatts():Float
		return this * 1e-6;

	/** Absolute value of this power. */
	public inline function abs():Power
		return new Power(this.abs());

	/** Lesser of this power and `other`. */
	public inline function min(other:Power):Power
		return new Power(this.min(other.toWatts()));

	/** Greater of this power and `other`. */
	public inline function max(other:Power):Power
		return new Power(this.max(other.toWatts()));

	/** Clamp this power to `[lo, hi]`. */
	public inline function clamp(lo:Power, hi:Power):Power
		return new Power(this.clamp(lo.toWatts(), hi.toWatts()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Power, tolerance:Power):Bool
		return (this - other.toWatts()).abs() <= tolerance.toWatts();

	/** Whether this power is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI watts. */
	public function toString():String
		return '${this}W';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Power, b:Power):Power
		return new Power(a.toWatts() + b.toWatts());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Power, b:Power):Power
		return new Power(a.toWatts() - b.toWatts());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Power):Power
		return new Power(-a.toWatts());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Power, factor:Float):Power
		return new Power(a.toWatts() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Power):Power
		return new Power(factor * a.toWatts());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Power, factor:Int):Power
		return new Power(a.toWatts() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Power):Power
		return new Power(factor * a.toWatts());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Power, divisor:Float):Power
		return new Power(a.toWatts() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Power, divisor:Int):Power
		return new Power(a.toWatts() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Power, b:Power):Float
		return a.toWatts() / b.toWatts();

	/** Compute `Torque` via `A / B` (`torqueAtSpeed`). */
	@:op(A / B) @:pure public static inline function torqueAtSpeed(power:Power, speed:AngularVelocity):Torque
		return Torque.nm(power.toWatts() / speed.toRadPerSec());

	/** Compute `AngularVelocity` via `A / B` (`angularVelocityForTorque`). */
	@:op(A / B) @:pure public static inline function angularVelocityForTorque(power:Power,
			torque:Torque):AngularVelocity
		return AngularVelocity.radPerSec(power.toWatts() / torque.toNm());

	/** Compute `Force` via `A / B` (`forceAtSpeed`). */
	@:op(A / B) @:pure public static inline function forceAtSpeed(power:Power, speed:Speed):Force
		return Force.n(power.toWatts() / speed.toMps());

	/** Compute `Speed` via `A / B` (`speedForForce`). */
	@:op(A / B) @:pure public static inline function speedForForce(power:Power, force:Force):Speed
		return Speed.mps(power.toWatts() / force.toN());

	/** Compute `Current` via `A / B` (`currentAtVoltage`). */
	@:op(A / B) @:pure public static inline function currentAtVoltage(power:Power, voltage:Voltage):Current
		return Current.amps(power.toWatts() / voltage.toVolts());

	/** Compute `Voltage` via `A / B` (`voltageForCurrent`). */
	@:op(A / B) @:pure public static inline function voltageForCurrent(power:Power, current:Current):Voltage
		return Voltage.volts(power.toWatts() / current.toAmps());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Power, b:Power):Bool
		return a.toWatts() < b.toWatts();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Power, b:Power):Bool
		return a.toWatts() <= b.toWatts();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Power, b:Power):Bool
		return a.toWatts() > b.toWatts();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Power, b:Power):Bool
		return a.toWatts() >= b.toWatts();
}

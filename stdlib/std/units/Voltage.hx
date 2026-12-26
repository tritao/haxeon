package std.units;

/**
 * An electrical potential difference stored in canonical SI volts (`V`). Zero-overhead `abstract(Float)` with no
 * implicit `Float` conversions; automatically satisfies `Equatable`, `Hashable`, `Comparable`, `Flat`, and `Portable`.
 */
abstract Voltage(Float) {
	/** Canonical HXON/Units dimension identifier for this quantity. */
	public static inline final DIMENSION:String = "voltage";

	/** Canonical SI volt (`1 V`). */
	unit V = 1.0;

	/** Millivolt (`1e-3 V`). */
	unit mV = 1e-3;

	/** Kilovolt (`1e3 V`). */
	unit kV = 1e3;

	inline function new(volts:Float)
		this = volts;

	/** Construct a voltage from volts (`V`). */
	public static inline function volts(value:Float):Voltage
		return new Voltage(value);

	/** Construct a voltage from volts (`V`). */
	public static inline function v(value:Float):Voltage
		return new Voltage(value);

	/** Construct a voltage from millivolts (`mV`). */
	public static inline function mv(value:Float):Voltage
		return new Voltage(value * 1e-3);

	/** Construct a voltage from kilovolts (`kV`). */
	public static inline function kv(value:Float):Voltage
		return new Voltage(value * 1e3);

	/** Zero voltage (`0 V`). */
	public static inline function zero():Voltage
		return new Voltage(0.0);

	/** Value in volts (`V`). */
	public inline function toVolts():Float
		return this;

	/** Value in volts (`V`). */
	public inline function toV():Float
		return this;

	/** Value in millivolts (`mV`). */
	public inline function toMv():Float
		return this * 1e3;

	/** Value in kilovolts (`kV`). */
	public inline function toKv():Float
		return this * 1e-3;

	/** Absolute value of this voltage. */
	public inline function abs():Voltage
		return new Voltage(this.abs());

	/** Lesser of this voltage and `other`. */
	public inline function min(other:Voltage):Voltage
		return new Voltage(this.min(other.toVolts()));

	/** Greater of this voltage and `other`. */
	public inline function max(other:Voltage):Voltage
		return new Voltage(this.max(other.toVolts()));

	/** Clamp this voltage to `[lo, hi]`. */
	public inline function clamp(lo:Voltage, hi:Voltage):Voltage
		return new Voltage(this.clamp(lo.toVolts(), hi.toVolts()));

	/** Whether `|this - other| <= tolerance`. */
	public inline function approxEqual(other:Voltage, tolerance:Voltage):Bool
		return (this - other.toVolts()).abs() <= tolerance.toVolts();

	/** Whether this voltage is zero. */
	public inline function isZero():Bool
		return this == 0.0;

	/** Whether the underlying value is finite. */
	public inline function isFinite():Bool
		return this.isFinite();

	/** Whether the underlying value is NaN. */
	public inline function isNaN():Bool
		return this.isNaN();

	/** Format in canonical SI volts. */
	public function toString():String
		return '${this}V';

	/** Sum of two quantities of the same dimension. */
	@:op(A + B) @:pure public static inline function add(a:Voltage, b:Voltage):Voltage
		return new Voltage(a.toVolts() + b.toVolts());

	/** Difference between two quantities of the same dimension. */
	@:op(A - B) @:pure public static inline function subtract(a:Voltage, b:Voltage):Voltage
		return new Voltage(a.toVolts() - b.toVolts());

	/** Additive inverse of this quantity. */
	@:op(-A) @:pure public static inline function negate(a:Voltage):Voltage
		return new Voltage(-a.toVolts());

	/** Scale this quantity by a floating-point factor. */
	@:op(A * B) @:pure public static inline function scale(a:Voltage, factor:Float):Voltage
		return new Voltage(a.toVolts() * factor);

	/** Scale this quantity by a leading floating-point factor. */
	@:op(A * B) @:pure public static inline function scaleLeft(factor:Float, a:Voltage):Voltage
		return new Voltage(factor * a.toVolts());

	/** Scale this quantity by an integer factor. */
	@:op(A * B) @:pure public static inline function scaleInt(a:Voltage, factor:Int):Voltage
		return new Voltage(a.toVolts() * factor);

	/** Scale this quantity by a leading integer factor. */
	@:op(A * B) @:pure public static inline function scaleIntLeft(factor:Int, a:Voltage):Voltage
		return new Voltage(factor * a.toVolts());

	/** Divide this quantity by a floating-point divisor. */
	@:op(A / B) @:pure public static inline function divideScalar(a:Voltage, divisor:Float):Voltage
		return new Voltage(a.toVolts() / divisor);

	/** Divide this quantity by an integer divisor. */
	@:op(A / B) @:pure public static inline function divideInt(a:Voltage, divisor:Int):Voltage
		return new Voltage(a.toVolts() / divisor);

	/** Dimensionless ratio of two quantities of the same dimension. */
	@:op(A / B) @:pure public static inline function ratio(a:Voltage, b:Voltage):Float
		return a.toVolts() / b.toVolts();

	/** Compute `Power` via `A * B` (`power`). */
	@:op(A * B) @:pure public static inline function power(voltage:Voltage, current:Current):Power
		return Power.watts(voltage.toVolts() * current.toAmps());

	/** Compute `Power` via `A * B` (`powerLeft`). */
	@:op(A * B) @:pure public static inline function powerLeft(current:Current, voltage:Voltage):Power
		return Power.watts(current.toAmps() * voltage.toVolts());

	/** Whether `a` is strictly less than `b`. */
	@:op(A < B) @:pure public static inline function less(a:Voltage, b:Voltage):Bool
		return a.toVolts() < b.toVolts();

	/** Whether `a` is less than or equal to `b`. */
	@:op(A <= B) @:pure public static inline function lessEqual(a:Voltage, b:Voltage):Bool
		return a.toVolts() <= b.toVolts();

	/** Whether `a` is strictly greater than `b`. */
	@:op(A > B) @:pure public static inline function greater(a:Voltage, b:Voltage):Bool
		return a.toVolts() > b.toVolts();

	/** Whether `a` is greater than or equal to `b`. */
	@:op(A >= B) @:pure public static inline function greaterEqual(a:Voltage, b:Voltage):Bool
		return a.toVolts() >= b.toVolts();
}

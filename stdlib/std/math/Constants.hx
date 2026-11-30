package std.math;

/** The constants of floating-point arithmetic, read as `Constants.PI` after `import std.math.Constants;`. */
class Constants {
	/** π, the ratio of a circle's circumference to its diameter. */
	public static inline final PI:Float = 3.141592653589793;

	/** e, the base of the natural logarithm. */
	public static inline final E:Float = 2.718281828459045;

	/** The value above every finite one. */
	public static inline final POSITIVE_INFINITY:Float = 1.0 / 0.0;

	/** The value below every finite one. */
	public static inline final NEGATIVE_INFINITY:Float = -1.0 / 0.0;

	/** Not a number: what an undefined operation answers, and the one value not equal to itself. */
	public static inline final NaN:Float = 0.0 / 0.0;
}

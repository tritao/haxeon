package std;

/**
 * An opaque value of any runtime type.
 *
 * Any non-`Void` value converts implicitly to `Any`, without exposing dynamic
 * field access or implicit downcasts. Narrow with `is` or convert explicitly
 * with `cast`.
 */
abstract Any(Dynamic) {
	inline function new(value:Dynamic)
		this = value;

	/** Wraps a value as `Any`. */
	@:from
	public static inline function of(value:Dynamic):Any
		return new Any(value);
}

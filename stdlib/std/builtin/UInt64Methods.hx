package std.builtin;

/**
	The statics of `UInt64`, the 64-bit unsigned integer (ADR 0024). A static marked `@:onType` is named on the type: `UInt64.MAX`
	(ADR 0007 section 26).
 **/
class UInt64Methods {
	/** `UInt64.MIN`: the least `UInt64`, 0. */
	@:onType public static inline final MIN:UInt64 = 0;

	/** `UInt64.MAX`: the greatest `UInt64`, 18446744073709551615. */
	@:onType public static inline final MAX:UInt64 = 0xFFFFFFFFFFFFFFFF;
}

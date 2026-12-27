package std.builtin;

/**
	The statics of `UInt32`, the 32-bit unsigned integer (ADR 0024). A static marked `@:onType` is named on the type: `UInt32.MAX`
	(ADR 0007 section 26).
 **/
class UInt32Methods {
	/** `UInt32.MIN`: the least `UInt32`, 0. */
	@:onType public static inline final MIN:UInt32 = 0;

	/** `UInt32.MAX`: the greatest `UInt32`, 4294967295. */
	@:onType public static inline final MAX:UInt32 = 0xFFFFFFFF;
}

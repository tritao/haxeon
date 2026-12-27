package std.builtin;

/**
	The statics of `UInt16`, the 16-bit unsigned integer (ADR 0024). A static marked `@:onType` is named on the type: `UInt16.MAX`
	(ADR 0007 section 26).
 **/
class UInt16Methods {
	/** `UInt16.MIN`: the least `UInt16`, 0. */
	@:onType public static inline final MIN:UInt16 = 0;

	/** `UInt16.MAX`: the greatest `UInt16`, 65535. */
	@:onType public static inline final MAX:UInt16 = 65535;
}

package std.builtin;

/**
	The statics of `UInt8`, the 8-bit unsigned integer (ADR 0024). A static marked `@:onType` is named on the type: `UInt8.MAX`
	(ADR 0007 section 26).
 **/
class UInt8Methods {
	/** `UInt8.MIN`: the least `UInt8`, 0. */
	@:onType public static inline final MIN:UInt8 = 0;

	/** `UInt8.MAX`: the greatest `UInt8`, 255. */
	@:onType public static inline final MAX:UInt8 = 255;
}

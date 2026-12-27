package std.builtin;

/**
	The statics of `Int8`, the 8-bit signed integer (ADR 0024). A static marked `@:onType` is named on the type: `Int8.MAX`
	(ADR 0007 section 26).
 **/
class Int8Methods {
	/** `Int8.MIN`: the least `Int8`, -128. */
	@:onType public static inline final MIN:Int8 = -128;

	/** `Int8.MAX`: the greatest `Int8`, 127. */
	@:onType public static inline final MAX:Int8 = 127;
}

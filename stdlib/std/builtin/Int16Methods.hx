package std.builtin;

/**
	The statics of `Int16`, the 16-bit signed integer (ADR 0024). A static marked `@:onType` is named on the type: `Int16.MAX`
	(ADR 0007 section 26).
 **/
class Int16Methods {
	/** `Int16.MIN`: the least `Int16`, -32768. */
	@:onType public static inline final MIN:Int16 = -32768;

	/** `Int16.MAX`: the greatest `Int16`, 32767. */
	@:onType public static inline final MAX:Int16 = 32767;
}

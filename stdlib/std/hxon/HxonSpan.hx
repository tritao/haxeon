package std.hxon;

/** A half-open range of bytes of the text read. */
typedef HxonSpan = {
	/** The first byte. */
	final start:Int;

	/** The byte after the last. */
	final end:Int;
}

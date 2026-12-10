package std;

/** What a failed runtime check found (`RuntimeError.kind`). The runtimes pass a kind by its index, in this order. */
enum RuntimeErrorKind {
	/** An index outside an array, or a byte outside a `Bytes`. */
	IndexOutOfBounds;

	/** A read, a write or a call through null. */
	NullAccess;

	/** A cast, or a conversion of a `Dynamic`, that does not hold. */
	InvalidCast;

	/** A negative length, or one too large to allocate. */
	InvalidLength;

	/** The runtime's own structures are not what the code built: a bug in the runtime, or in unsafe code. */
	InvalidState;
}

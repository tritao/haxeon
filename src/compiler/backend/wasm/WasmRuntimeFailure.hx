package compiler.backend.wasm;

/**
 * A failed runtime check of a Wasm module, named once for both Wasm backends. A program that catches exceptions catches its
 * message, the string HashLink's runtime throws for the same check, so a failure reads the same on every target; a module
 * without exceptions traps instead. Never a null exception: code that keeps a failure to rethrow later reads null as none.
 */
enum abstract WasmRuntimeFailure(String) to String {
	var IndexOutOfBounds = "Array index out of bounds";
	var NullAccess = "Null access";

	/** HashLink names both types; the checks that throw this know neither where they fail. */
	var InvalidCast = "Invalid cast";

	var ElementTypeMismatch = "Array element type mismatch";
	var NotValueArray = "Expected an inline value array";
	var InvalidValueArrayLayout = "Invalid inline value array layout";
	var ValueArrayTooLarge = "Value array is too large";
	var NegativeResize = "Array.resize length must be non-negative";
	var IncompatibleValueArrays = "Incompatible inline value arrays";
	var InvalidLaneFailure = "Invalid lane runtime failure";
	var NullInt64Text = "Cannot parse a null Int64 string";
	var InvalidInt64Text = "Invalid Int64 string";
	var EmptyPop = "Array.pop on an empty array";
	var EmptyShift = "Array.shift on an empty array";
	var IteratorExhausted = "Iterator has no next value";
	var NegativeByteLength = "Negative byte length";
	var BytesOutOfBounds = "Bytes access out of bounds";
	var InvalidRootStorage = "HXI structure root storage is invalid";

	/** Wasm GC keeps static data as words, so `RuntimeData.loadI32` needs an aligned address there. */
	var MisalignedStaticData = "RuntimeData address is not word-aligned";

	/** The failures the portable lane policy's `fail` primitive raises, by its error code (as HashLink's runtime numbers them). */
	public static final LANE_FAILURES:Array<WasmRuntimeFailure> = [
		IndexOutOfBounds,
		NegativeResize,
		ValueArrayTooLarge,
		IncompatibleValueArrays
	];

	/** The failures of inline value arrays and the lane storage under them. */
	public static final VALUE_ARRAY_FAILURES:Array<WasmRuntimeFailure> = [
		IndexOutOfBounds,
		NullAccess,
		ElementTypeMismatch,
		NotValueArray,
		InvalidValueArrayLayout,
		ValueArrayTooLarge,
		NegativeResize,
		IncompatibleValueArrays,
		InvalidLaneFailure
	];
}

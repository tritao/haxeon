package compiler.backend.wasm.runtime;

import compiler.ir.names.IrRuntimeFailure;

/**
 * A failed runtime check of a Wasm module, named once for both Wasm backends. A module that can throw passes the failure's
 * `kind` to `std.RuntimeError.raise` (ADR 0033), which throws the `RuntimeError` every target throws for it; a module
 * without exceptions traps. The names say which check failed where the code makes it; the kind is what a program sees.
 */
enum abstract WasmRuntimeFailure(String) {
	var IndexOutOfBounds = "index-out-of-bounds";
	var NullAccess = "null-access";
	var InvalidCast = "invalid-cast";
	var ElementTypeMismatch = "element-type-mismatch";
	var NotValueArray = "not-value-array";
	var InvalidValueArrayLayout = "invalid-value-array-layout";
	var ValueArrayTooLarge = "value-array-too-large";
	var NegativeResize = "negative-resize";
	var IncompatibleValueArrays = "incompatible-value-arrays";
	var InvalidLaneFailure = "invalid-lane-failure";
	var EmptyPop = "empty-pop";
	var EmptyShift = "empty-shift";
	var IteratorExhausted = "iterator-exhausted";
	var NegativeByteLength = "negative-byte-length";
	var BytesOutOfBounds = "bytes-out-of-bounds";
	var InvalidRootStorage = "invalid-root-storage";

	/** Wasm GC keeps static data as words, so `RuntimeData.loadI32` needs an aligned address there. */
	var MisalignedStaticData = "misaligned-static-data";

	/** The failures the portable lane policy's `fail` primitive raises, by its error code (as HashLink's runtime numbers them). */
	public static final LANE_FAILURES:Array<WasmRuntimeFailure> = [
		IndexOutOfBounds,
		NegativeResize,
		ValueArrayTooLarge,
		IncompatibleValueArrays
	];

	/** The index of the `std.RuntimeErrorKind` this failure is, in that enum's order (`IrRuntimeFailure`'s kinds). */
	public function kind():Int
		return switch (cast this:WasmRuntimeFailure) {
			case IndexOutOfBounds, EmptyPop, EmptyShift, IteratorExhausted,
				BytesOutOfBounds: IrRuntimeFailure.INDEX_OUT_OF_BOUNDS;
			case NullAccess: IrRuntimeFailure.NULL_ACCESS;
			case InvalidCast, ElementTypeMismatch: IrRuntimeFailure.INVALID_CAST;
			case ValueArrayTooLarge, NegativeResize, NegativeByteLength: IrRuntimeFailure.INVALID_LENGTH;
			case NotValueArray, InvalidValueArrayLayout, IncompatibleValueArrays, InvalidLaneFailure,
				InvalidRootStorage,
				MisalignedStaticData: IrRuntimeFailure.INVALID_STATE;
		};
}

package compiler.ir;

/** Helpers for receiver-check pseudo-fields and array runtime natives that check their array argument. */
class IrReceiverCheck {
	/** A pseudo-field lowered as a null check on the holder, with no actual storage slot. */
	public static inline final CHECK_FIELD = "$wasm-gc:check-holder";

	/**
	 * Whether a call of `name` is an array runtime native that reads its first argument, the array, as a field read does: it
	 * checks the array as a receiver. An allocation has no array yet and a cast passes null through.
	 */
	public static function readsArray(name:String):Bool
		return name.byteLength() > 8 && name.utf8Bytes().get(0) == 95 && name.utf8Bytes().get(1) == 95
			&& name.utf8Bytes().get(2) == 97 && name.startsWith("__array_")
			&& !allocatesArray(name) && name != "__array_check_cast"
			&& compiler.ir.passes.enums.IrArrayRuntimeNatives.isStorage(name);

	/** Whether a call of `name` makes a new array, which is never null. */
	public static function allocatesArray(name:String):Bool
		return name.byteLength() > 14 && name.utf8Bytes().get(0) == 95 && name.utf8Bytes().get(1) == 95
			&& name.utf8Bytes().get(2) == 97 && name.startsWith("__array_alloc_");
}

package compiler.ir.model;

import compiler.ir.names.IrReceiverCheck;
import compiler.ir.names.IrReferenceIdentity;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.passes.scalars.IrScalarWordBits;
import compiler.ir.passes.values.IrValueLaneReference;

/**
 * An operation a call names that no function or native of the program implements: each backend and the interpreter carry it out in
 * place. Its symbol declares it, classified once (`IrSymbol.intrinsic`), so the passes, the verifier and the backends switch on
 * this, not on the name, which is only its linkage. `NotIntrinsic` is every other call.
 */
enum abstract IrIntrinsic(Int) to Int {
	var NotIntrinsic = 0;

	/** `(reference or enum tag) -> Void`: fails as a null access when its receiver is null (`IrReceiverCheck`). */
	var ReceiverCheck = 1;

	/** `(reference, reference) -> Bool`: whether two references are the same object (`IrReferenceIdentity`). */
	var ReferenceIdentity = 2;

	/** A nominal scalar into its storage word, unchanged (`IrScalarWordBits`): an enum tag into `I32`, a pointer into `I64`. */
	var ScalarWordPack = 3;

	/** A storage word back into its nominal scalar, unchanged (`IrScalarWordBits`). */
	var ScalarWordUnpack = 4;

	/** A reference into the opaque carrier of a traced lane slot, never boxed (`IrValueLaneReference`). */
	var LaneReferencePack = 5;

	/** A lane slot's carrier back into the reference it holds (`IrValueLaneReference`). */
	var LaneReferenceUnpack = 6;

	/** `(size) -> area`: a call's result area in this HashLink frame (`IrHlFrameStorage`). */
	var ResultArea = 7;

	/** `(area, offset, value) -> Void`: a result stored into its area. */
	var AreaStore = 8;

	/** `(area, offset) -> value`: a result loaded back from its area. */
	var AreaLoad = 9;

	/** `(size) -> RawPtr`: bytes in this HashLink frame that native code writes into (`RawPtr.frameBytes`). */
	var FrameBytes = 10;

	/** Wasm scalar ABI multi-value return marker (`WasmScalarAbi.RETURN_MARKER`). */
	var WasmScalarReturn = 11;

	/** `(exception:Dyn, thrown:Bool) -> Void`: Wasm scalar ABI conditional rethrow marker (`WasmScalarAbi.RETHROW_MARKER`). */
	var WasmScalarRethrow = 12;

	public static inline final WASM_SCALAR_RETURN = "$wasm:scalar-return";
	public static inline final WASM_SCALAR_RETHROW = "$wasm:scalar-rethrow";

	/** The intrinsic whose linkage name is `name`, else `NotIntrinsic`: `IrSymbol` asks once per name. */
	public static function of(name:String):IrIntrinsic
		return switch name {
			case IrReceiverCheck.NAME: ReceiverCheck;
			case IrReferenceIdentity.NAME: ReferenceIdentity;
			case IrScalarWordBits.PACK: ScalarWordPack;
			case IrScalarWordBits.UNPACK: ScalarWordUnpack;
			case IrValueLaneReference.PACK: LaneReferencePack;
			case IrValueLaneReference.UNPACK: LaneReferenceUnpack;
			case IrHlFrameStorage.RESULT_AREA: ResultArea;
			case IrHlFrameStorage.AREA_STORE: AreaStore;
			case IrHlFrameStorage.AREA_LOAD: AreaLoad;
			case IrHlFrameStorage.FRAME_BYTES: FrameBytes;
			case WASM_SCALAR_RETURN: WasmScalarReturn;
			case WASM_SCALAR_RETHROW: WasmScalarRethrow;
			default: NotIntrinsic;
		};
}

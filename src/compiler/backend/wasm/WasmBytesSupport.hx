package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmInstruction;

/**
 * Shared backend-agnostic byte-buffer bounds checks for Wasm32 (`linear/WasmLinearBytes.hx`) and Wasm GC
 * (`gc/WasmGcBytes.hx`).
 */
class WasmBytesSupport {
	/** Pushes whether `width` bytes at `indexLocal` are outside a buffer whose length is loaded by `loadLength`. */
	public static function byteIndexOutside(indexLocal:Int, width:Int,
			loadLength:Array<WasmInstruction>):Array<WasmInstruction> {
		// A length is never negative, so for one byte an unsigned comparison also rejects a negative index.
		if (width == 1)
			return [LocalGet(indexLocal)].concat(loadLength).concat([I32LtU, I32Eqz]);
		return [LocalGet(indexLocal), I32Const(0), I32LtS].concat(loadLength).concat([
			I32Const(width),
			I32Sub,
			LocalGet(indexLocal),
			I32LtS,
			I32Or
		]);
	}

	/** Pushes whether `lengthLocal` bytes at `offsetLocal` are outside a buffer whose length is loaded by `loadLength`. */
	public static function byteRangeOutside(offsetLocal:Int, lengthLocal:Int,
			loadLength:Array<WasmInstruction>):Array<WasmInstruction>
		return [
			LocalGet(offsetLocal),
			I32Const(0),
			I32LtS,
			LocalGet(lengthLocal),
			I32Const(0),
			I32LtS,
			I32Or
		].concat(loadLength).concat([
			LocalGet(offsetLocal),
			I32Sub,
			LocalGet(lengthLocal),
			I32LtS,
			I32Or
		]);

	/** Emits `trap` if `[offsetLocal, offsetLocal + lengthLocal)` is outside a buffer of length `loadLength`. */
	public static function checkedByteRange(offsetLocal:Int, lengthLocal:Int,
			loadLength:Array<WasmInstruction>, trap:Array<WasmInstruction>):Array<WasmInstruction>
		return [LocalGet(offsetLocal), I32Const(0), I32LtS, If(null)].concat(trap)
			.concat([End, LocalGet(lengthLocal), I32Const(0), I32LtS, If(null)])
			.concat(trap)
			.concat([End])
			.concat(loadLength)
			.concat([LocalGet(offsetLocal), I32LtS, If(null)])
			.concat(trap)
			.concat([End])
			.concat(loadLength)
			.concat([LocalGet(offsetLocal), I32Sub, LocalGet(lengthLocal), I32LtS, If(null)])
			.concat(trap)
			.concat([End]);

	/** Emits `trap` if `width` bytes at `indexLocal` are outside a buffer of length `loadLength`. */
	public static function checkedByteIndex(indexLocal:Int, width:Int, loadLength:Array<WasmInstruction>,
			trap:Array<WasmInstruction>):Array<WasmInstruction>
		return [LocalGet(indexLocal), I32Const(0), I32LtS, If(null)].concat(trap)
			.concat([End])
			.concat(loadLength)
			.concat([I32Const(width), I32LtS, If(null)])
			.concat(trap)
			.concat([End])
			.concat(loadLength)
			.concat([I32Const(width), I32Sub, LocalGet(indexLocal), I32LtS, If(null)])
			.concat(trap)
			.concat([End]);

	/** Computes `rootIndex = (offset >>> 2) + 1` and traps if `rootIndex >= rootsLength`. */
	public static function checkedStructRootIndex(offsetLocal:Int, indexLocal:Int,
			loadRootsLength:Array<WasmInstruction>, trap:Array<WasmInstruction>):Array<WasmInstruction>
		return [
			LocalGet(offsetLocal),
			I32Const(2),
			I32ShrU,
			I32Const(1),
			I32Add,
			LocalTee(indexLocal)
		].concat(loadRootsLength).concat([
			I32LtS,
			I32Eqz,
			If(null)
		]).concat(trap).concat([End]);
}

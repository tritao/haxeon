package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.core.InternalError;
import compiler.ir.model.IrBody;

/** Captures phi operands before any destination is overwritten on an edge. */
class WasmPhiLower {
	/** Sets `temporary` to the input of the phi `row` of `ir` that comes from the block in `predecessor`. */
	public static function capture(body:Array<WasmInstruction>, ir:IrBody, row:Int, values:Map<Int, Int>,
			predecessor:Int, temporary:Int):Void {
		for (index in 0...ir.operandCount(row)) {
			push(body, [
				WasmInstruction.LocalGet(predecessor),
				WasmInstruction.I32Const(ir.auxInt(row, index)),
				WasmInstruction.I32Eq,
				WasmInstruction.If(null),
				WasmInstruction.LocalGet(requiredLocal(values, ir.operand(row, index))),
				WasmInstruction.LocalSet(temporary),
				WasmInstruction.End
			]);
		}
	}

	static function requiredLocal(values:Map<Int, Int>, valueId:Int):Int {
		var local = values.get(valueId);
		if (local == null)
			throw new InternalError('Missing Wasm local for value $valueId');
		return local;
	}

	static function push(body:Array<WasmInstruction>, instructions:Array<WasmInstruction>):Void
		for (instruction in instructions)
			body.push(instruction);
}

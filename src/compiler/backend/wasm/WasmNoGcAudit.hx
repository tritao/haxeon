package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmScalarLocals;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.core.SourceAnchor.SourceAnchors;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.analysis.IrNoGcAudit;

/**
 * The audit of `@:noGc` functions (`IrNoGcAudit`) of a Wasm build. Until the target layer has run, a struct that a call returns
 * in registers is an object in the IR, so what is judged is the program the target layer made, just before the module is emitted
 * from it: with its scalar ABI, its flattened fields and the values lowering keeps in locals (`WasmScalarLocals`).
 */
class WasmNoGcAudit {
	/** `objects` are the objects as laid out, with their struct fields in place, and `emitted` gives the body a function is emitted from. */
	public static function run(program:IrProgram, abi:WasmScalarAbi, objects:IrObjectTable, reachable:SymbolMap<Bool>,
			@:escaping emitted:(IrFunction) -> IrFunction, sources:SourceAnchors):Void {
		var copied = abi.copiedFunctions();
		IrNoGcAudit.auditFinal(program, sources, {emitted: emitted,
			locals: body -> locals(body, abi.isValue, objects),
			returnsInRegisters: (receiver, method) -> {
				var key = SymbolTable.known(WasmScalarAbi.virtualKey(receiver, method));
				return !key.isNone() && abi.scalarVirtuals.exists(key);
			},
				isCopied: fn -> copied.exists(fn.symbol.symbolId()),
				isReached: fn -> reachable.exists(fn.symbol.symbolId())});
	}

	/** The structs `body` makes that lowering keeps in locals, by value id. */
	public static function locals(body:IrBody, isValue:(IrType) -> Bool, objects:IrObjectTable):Map<Int, Bool> {
		var kept = new WasmScalarLocals(body, isValue, name -> {
			var object = objects.get(name);
			return object == null ? [] : object.fields;
		}, _ -> WasmValueType.I32, _ -> 0);
		return [for (id in kept.all().keys()) id => true];
	}
}

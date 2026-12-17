package compiler.backend.wasm.linear;

import compiler.core.Symbol.SymbolTable;
import compiler.core.InternalError;
import compiler.ir.Ir.IrType;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.runtime.RuntimeType;

/** The runtime's walk records on wasm32, which loops over a map walk with (ADR 0029). */
class WasmLinearWalkRecords {
	/** The runtime type of a walk record, which the collector traces (`WasmLinearGc`). */
	public static final MAP_WALK_TYPE:IrType = Abstract(SymbolTable.intern(RuntimeType.MAP_WALK));

	/** The walk record operation `symbol` names, under the native name `name`, or null for any other symbol. */
	public static function define(context:WasmLinearContext, name:String, symbol:String):Null<Int> {
		var walkOperation = RuntimeType.walkOperation(symbol);
		return walkOperation == null ? null : defineWalk(context, name, walkOperation);
	}

	/**
	 * The walk record operation `operation` (`RuntimeType.WALK_PREFIX`), under the native name `name`. A record holds
	 * its successor and the block of positions dropped, 0 for every position (`WasmLayout.MAP_WALK_*`).
	 */
	static function defineWalk(context:WasmLinearContext, name:String, operation:String):Int {
		var module = context.module;
		function newRecord():Int
			return context.runtimeFunction(RuntimeType.WALK_PREFIX + "new");
		return switch operation {
			// translate(record, position): the position less the dropped positions before it; 0 after a clear.
			// Locals: drops 2, index 3, count 4.
			case "translate": module.addFunction(WasmFunctionBuilder.fromRaw(name,
				{parameters: [I32, I32], results: [I32]}, [{type: I32}, {type: I32}, {type: I32}], [
					LocalGet(0),
					I32Load(WasmLayout.MAP_WALK_DROPS_OFFSET),
					LocalTee(2),
					I32Eqz,
					If(null),
					I32Const(0),
					Return,
					End,
					LocalGet(2),
					I32Load(WasmLayout.MAP_WALK_DROPS_COUNT_OFFSET),
					LocalSet(4),
					Block(null),
					Loop(null),
					LocalGet(3),
					LocalGet(4),
					I32LtS,
					I32Eqz,
					BrIf(1),
					LocalGet(2),
					LocalGet(3),
					I32Const(4),
					I32Mul,
					I32Add,
					I32Load(WasmLayout.MAP_WALK_DROPS_DATA_OFFSET),
					LocalGet(1),
					I32LtS,
					I32Eqz,
					BrIf(1),
					LocalGet(3),
					I32Const(1),
					I32Add,
					LocalSet(3),
					Br(0),
					End,
					End,
					LocalGet(1),
					LocalGet(3),
					I32Sub,
					Return
				]));
			case "successor": module.addFunction(WasmFunctionBuilder.fromRaw(name,
				{parameters: [I32], results: [I32]}, [], [
					LocalGet(0),
					I32Load(WasmLayout.MAP_WALK_NEXT_OFFSET),
					Return
				]));
			case "new": module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [], results: [I32]},
				[{type: I32}], [
					I32Const(WasmLayout.MAP_WALK_SIZE),
					Call(context.allocatorFunction),
					LocalTee(0),
					I32Const(module.runtimeTypeId(MAP_WALK_TYPE)),
					I32Store(0),
					LocalGet(0),
					I32Const(0),
					I32Store(4),
					LocalGet(0),
					I32Const(0),
					I32Store(WasmLayout.MAP_WALK_NEXT_OFFSET),
					LocalGet(0),
					I32Const(0),
					I32Store(WasmLayout.MAP_WALK_DROPS_OFFSET),
					LocalGet(0),
					Return
				]));
			// moved(record, dropped): a block for `dropped` positions, then the successor. Local: block 2.
			case "moved": module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]},
				[{type: I32}], [
					LocalGet(1),
					I32Const(4),
					I32Mul,
					I32Const(WasmLayout.MAP_WALK_DROPS_DATA_OFFSET),
					I32Add,
					Call(context.allocatorFunction),
					LocalTee(2),
					I32Const(module.runtimeTypeId(I32)),
					I32Store(0),
					LocalGet(2),
					LocalGet(1),
					I32Store(WasmLayout.MAP_WALK_DROPS_COUNT_OFFSET),
					LocalGet(0),
					LocalGet(2),
					I32Store(WasmLayout.MAP_WALK_DROPS_OFFSET),
					LocalGet(0),
					Call(newRecord()),
					I32Store(WasmLayout.MAP_WALK_NEXT_OFFSET),
					LocalGet(0),
					I32Load(WasmLayout.MAP_WALK_NEXT_OFFSET),
					Return
				]));
			// drop(record, index, position): the `index`th position the move dropped.
			case "drop": module.addFunction(WasmFunctionBuilder.fromRaw(name,
				{parameters: [I32, I32, I32], results: []}, [], [
					LocalGet(0),
					I32Load(WasmLayout.MAP_WALK_DROPS_OFFSET),
					LocalGet(1),
					I32Const(4),
					I32Mul,
					I32Add,
					LocalGet(2),
					I32Store(WasmLayout.MAP_WALK_DROPS_DATA_OFFSET)
				]));
			case "cleared": module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]},
				[], [
					LocalGet(0),
					Call(newRecord()),
					I32Store(WasmLayout.MAP_WALK_NEXT_OFFSET),
					LocalGet(0),
					I32Load(WasmLayout.MAP_WALK_NEXT_OFFSET),
					Return
				]));
			default: throw new InternalError('Unknown Wasm walk record operation "$operation"');
		};
	}
}

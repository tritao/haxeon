package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.runtime.RuntimeType;

/** The runtime's walk records on Wasm GC, which loops over a map walk with (ADR 0029). */
class WasmGcWalkRecords {
	/** The fields of a walk record: the record the map took when it moved its entries, and the positions it dropped. */
	static inline final WALK_NEXT = 0;

	static inline final WALK_DROPS = 1;

	/**
	 * The runtime's walk record operation `operation` (`RuntimeType.WALK_PREFIX`), under the native name `name`. A record
	 * is a struct of the successor and the dropped positions, null for every position: the standard library's maps record
	 * their moves through these (`std.collections.MapWalkRecord`).
	 */
	public static function add(module:WasmModule, plan:WasmGcTypePlan, name:String, operation:String):Int {
		var walkType = plan.walkRecordTypeIndex,
			indexType = plan.walkDropsTypeIndex,
			record = plan.valueType(Abstract(SymbolTable.intern(RuntimeType.MAP_WALK))),
			walkReference:WasmValueType = Ref({nullable: false, heap: Type(walkType)});
		function asWalk(local:Int):Array<WasmInstruction>
			return [LocalGet(local), RefCast({nullable: false, heap: Type(walkType)})];
		/** Links a new record as the successor of the record in local 2, and returns it. */
		function linkSuccessor():Array<WasmInstruction>
			return [
				LocalGet(2),
				StructNewDefault(walkType),
				StructSet(walkType, WALK_NEXT),
				LocalGet(2),
				StructGet(walkType, WALK_NEXT),
				Return
			];
		return switch operation {
			case "new": module.addFunction(new WasmFunction(name, {parameters: [], results: [record]}, [], [
				StructNewDefault(walkType),
				Return
			]));
			case "moved": module.addFunction(new WasmFunction(name, {parameters: [record, I32], results: [record]},
				[{type: walkReference}], asWalk(0).concat([
					LocalSet(2),
					LocalGet(2),
					LocalGet(1),
					ArrayNewDefault(indexType),
					StructSet(walkType, WALK_DROPS)
				]).concat(linkSuccessor())));
			case "drop": module.addFunction(new WasmFunction(name, {parameters: [record, I32, I32], results: []}, [],
				asWalk(0).concat([
					StructGet(walkType, WALK_DROPS),
					LocalGet(1),
					LocalGet(2),
					ArraySet(indexType),
					Return
				])));
			case "cleared": module.addFunction(new WasmFunction(name, {parameters: [record], results: [record]}, [
				{type: I32},
				{type: walkReference}
			], asWalk(0).concat([LocalSet(2)]).concat(linkSuccessor())));
			case "translate": module.addFunction(new WasmFunction(name, {
				parameters: [record, I32],
				results: [I32]
			}, [
				{type: Ref({nullable: true, heap: Type(indexType)})},
				{type: I32}
			], [
				LocalGet(0),
				RefCast({nullable: false, heap: Type(walkType)}),
				StructGet(walkType, WALK_DROPS),
				LocalTee(2),
				RefIsNull,
				If(null),
				I32Const(0),
				Return,
				End,
				Block(null),
				Loop(null),
				LocalGet(3),
				LocalGet(2),
				ArrayLen,
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(2),
				LocalGet(3),
				ArrayGet(indexType),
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
			case "successor": module.addFunction(new WasmFunction(name, {parameters: [record], results: [record]},
				[], [
					LocalGet(0),
					RefCast({nullable: false, heap: Type(walkType)}),
					StructGet(walkType, WALK_NEXT),
					Return
				]));
			default: throw new InternalError('Unknown Wasm GC walk record operation "$operation"');
		};
	}
}

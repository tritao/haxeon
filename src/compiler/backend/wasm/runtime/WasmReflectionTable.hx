package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmTypeIdPlan;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrProgram;

private typedef ReflectionRow = {
	final typeId:Int;
	final functions:Array<Null<String>>;
}

/**
 * The table both Wasm backends use to dispatch field reflection over object layouts (`__reflect_object_*`): one row per
 * class, sorted by the class id in the object header, holding a function-table slot for each operation. The program
 * carries one function per layout; looking a value's row up is a binary search whose cost does not depend on how many
 * classes there are. Rows are little-endian 32-bit words, so linear memory and a Wasm GC array read the same bytes.
 */
class WasmReflectionTable {
	public static final OPERATIONS = [
		"__reflect_object_field",
		"__reflect_object_set_field",
		"__reflect_object_field_count",
		"__reflect_object_field_name",
		"__reflect_object_delete_field"
	];

	public static inline final ENTRY_FUNCTION = "__reflect_object_entry";

	/** Class id, then one slot for each of OPERATIONS. */
	public static inline final ROW_SIZE = 24;

	public static inline final ROW_WORDS = 6;

	public static function operationIndex(symbol:String):Int
		return OPERATIONS.indexOf(symbol);

	public static function declares(program:IrProgram, ?usedNatives:Map<String, Bool>):Bool {
		for (native in program.natives)
			if ((usedNatives == null || usedNatives.exists(native.name)) && operationIndex(native.symbol) >= 0)
				return true;
		return false;
	}

	/**
	 * A row for every class that has a layout of its own or inherits one, naming the per-layout functions of the nearest
	 * layout up its base chain, so an instance of a class that is not itself reflected still reflects as its base does.
	 */
	static function rows(program:IrProgram, typeIds:WasmTypeIdPlan, ?usedNatives:Map<String, Bool>,
			?reachable:SymbolMap<Bool>):Array<ReflectionRow> {
		var nativeNames:Array<Null<String>> = [for (_ in OPERATIONS) null],
			functionNames:Map<String, Bool> = [
				for (fn in program.functions)
					if (reachable == null || reachable.exists(fn.symbol.symbolId())) fn.name => true
			],
			objects = [for (object in program.objects) object.name => object];
		for (native in program.natives) {
			if (usedNatives != null && !usedNatives.exists(native.name))
				continue;
			var index = operationIndex(native.symbol);
			if (index >= 0)
				nativeNames[index] = native.name;
		}
		var result:Array<ReflectionRow> = [];
		for (object in program.objects) {
			var functions:Array<Null<String>> = [for (_ in OPERATIONS) null],
				owner:Null<String> = object.name,
				found = false;
			while (owner != null && !found) {
				for (index in 0...OPERATIONS.length) {
					var native = nativeNames[index];
					if (native != null && functionNames.exists('$native.$owner')) {
						functions[index] = '$native.$owner';
						found = true;
					}
				}
				if (!found) {
					var base = objects.get(owner);
					owner = base == null ? null : base.base;
				}
			}
			if (found)
				result.push({typeId: typeIds.id(Obj(SymbolTable.intern(object.name))), functions: functions});
		}
		result.sort((left, right) -> left.typeId < right.typeId ? -1 : left.typeId > right.typeId ? 1 : 0);
		return result;
	}

	/** Bytes the table needs; the contents are filled in once function-table slots are known (finalize). */
	public static function tableSize(program:IrProgram, typeIds:WasmTypeIdPlan, ?usedNatives:Map<String, Bool>,
			?reachable:SymbolMap<Bool>):Int
		return declares(program, usedNatives) ? rows(program, typeIds, usedNatives, reachable).length * ROW_SIZE : 0;

	/** Writes the rows once every function has a slot in the table; a function the program never reaches gets -1. */
	public static function fill(bytes:std.bytes.Bytes, program:IrProgram, slots:Map<String, Int>,
			typeIds:WasmTypeIdPlan, ?usedNatives:Map<String, Bool>, ?reachable:SymbolMap<Bool>):Void {
		var all = rows(program, typeIds, usedNatives, reachable);
		for (index in 0...all.length) {
			var offset = index * ROW_SIZE;
			bytes.setInt32(offset, all[index].typeId);
			for (column in 0...OPERATIONS.length) {
				var name = all[index].functions[column],
					slot = name == null ? null : slots.get(name);
				bytes.setInt32(offset + 4 + 4 * column, slot == null ? -1 : slot);
			}
		}
	}

	/**
	 * Shared dispatch body for `__reflect_object_*`: looks up the value's row via `entryFn`, loads the function-table
	 * slot for the requested column, and tail-calls it through `CallIndirect(callType)` or returns `fallback`.
	 */
	public static function emitDispatch(entryFn:Int, argCount:Int, callType:Int, rowLocal:Int, slotLocal:Int,
			rowMissingCond:Array<WasmInstruction>, loadSlot:Array<WasmInstruction>,
			fallback:Array<WasmInstruction>):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(0), Call(entryFn), LocalTee(rowLocal)]
			.concat(rowMissingCond)
			.concat([If(null)])
			.concat(fallback)
			.concat([Return, End])
			.concat(loadSlot)
			.concat([LocalTee(slotLocal), I32Const(0), I32LtS, If(null)])
			.concat(fallback)
			.concat([Return, End]);
		for (index in 0...argCount)
			body.push(LocalGet(index));
		body.push(LocalGet(slotLocal));
		body.push(CallIndirect(callType));
		body.push(Return);
		return body;
	}

	/**
	 * Shared binary-search loop over `count` sorted rows for `idLocal`. `loadKeyAtMiddle` reads row `middleLocal`'s
	 * key into `keyLocal`; `foundValue` pushes the value to return on match; `notFoundValue` is returned otherwise.
	 */
	public static function emitBinarySearch(idLocal:Int, lowLocal:Int, highLocal:Int, middleLocal:Int, keyLocal:Int,
			count:Int, loadKeyAtMiddle:Array<WasmInstruction>, foundValue:Array<WasmInstruction>,
			notFoundValue:WasmInstruction):Array<WasmInstruction>
		return [
			I32Const(0),
			LocalSet(lowLocal),
			I32Const(count),
			LocalSet(highLocal),
			Block(null),
			Loop(null),
			LocalGet(lowLocal),
			LocalGet(highLocal),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(lowLocal),
			LocalGet(highLocal),
			I32Add,
			I32Const(1),
			I32ShrU,
			LocalSet(middleLocal)
		].concat(loadKeyAtMiddle).concat([
			LocalSet(keyLocal),
			LocalGet(keyLocal),
			LocalGet(idLocal),
			I32Eq,
			If(null)
		]).concat(foundValue).concat([
			Return,
			End,
			LocalGet(keyLocal),
			LocalGet(idLocal),
			I32LtS,
			If(null),
			LocalGet(middleLocal),
			I32Const(1),
			I32Add,
			LocalSet(lowLocal),
			Else,
			LocalGet(middleLocal),
			LocalSet(highLocal),
			End,
			Br(0),
			End,
			End,
			notFoundValue,
			Return
		]);
}

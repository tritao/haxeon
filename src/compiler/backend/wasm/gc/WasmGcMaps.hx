package compiler.backend.wasm.gc;

import compiler.backend.wasm.gc.WasmGcTypePlan.WasmGcMapTypePlan;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;
import compiler.ir.model.Ir.IrNative;
import compiler.ir.model.Ir.IrType;
import compiler.runtime.RuntimeType;

/** The functions every operation on one map type shares: all take the map first and work through its hash index. */
typedef WasmGcMapHelpers = {
	final hash:Int;
	final findSlot:Int;
	final find:Int;
	final insertSlot:Int;
	final rebuild:Int;
	final removeSlot:Int;
	final compact:Int;
}

/**
 * Lowers specialized Haxe maps to GC structs: typed key and value arrays in insertion order, plus a hash index of entry
 * positions. A removed entry stays in place as a tombstone (its `LIVE` flag cleared) until an insertion finds no room and
 * compacts the arrays, so removal never moves an entry and a loop can walk the entries where they are, in the same order
 * as on HashLink.
 */
class WasmGcMaps {
	/** Entries and tombstones, in insertion order: where the next new key goes. */
	public static inline final USED = 0;

	static inline final CAPACITY = 1;

	public static inline final KEYS = 2;
	public static inline final VALUES = 3;

	static inline final INDEX = 4;

	/** Live entries. */
	static inline final SIZE = 5;

	/** Per entry position, 1 while the entry is live. */
	public static inline final LIVE = 6;

	/** The walk record loops over the map walk with, from the first loop; null before. */
	static inline final WALK = 7;

	/** The fields of a walk record: the record the map took when it moved its entries, and the positions it dropped. */
	static inline final WALK_NEXT = 0;

	static inline final WALK_DROPS = 1;

	public static function add(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan, native:IrNative,
			mapName:String, operation:String):Int {
		var map = plan.mapPlan(mapName),
			mapType = plan.mapType(mapName),
			mapReference = Ref({nullable: true, heap: Type(mapType)}),
			name = '__${mapName}_$operation';
		return switch operation {
			case "alloc": addAlloc(module, name, plan, map, mapType, mapReference);
			case "set": addSet(module, name, plan, map, mapType, mapReference,
				ensureHelpers(module, functions, plan, mapName));
			case "exists": addExists(module, name, plan, map, mapType, mapReference,
				ensureHelpers(module, functions, plan, mapName).find);
			case "get": addGet(module, name, plan, map, mapType, mapReference,
				ensureHelpers(module, functions, plan, mapName).find);
			case "index": module.addFunction(new WasmFunction(name, {
				parameters: [mapReference, plan.valueType(map.keyType)],
				results: [I32]
			}, [], [
				LocalGet(0),
				LocalGet(1),
				Call(ensureHelpers(module, functions, plan, mapName).find),
				Return
			]));
			case "value": addValue(module, name, plan, map, mapType, mapReference);
			case "key": addKey(module, name, plan, map, mapType, mapReference);
			case "walk": addWalk(module, name, plan, mapType, mapReference);
			case "end": module.addFunction(new WasmFunction(name, {parameters: [mapReference], results: [I32]}, [], [
				LocalGet(0),
				StructGet(mapType, USED),
				Return
			]));
			case "next": addNext(module, name, plan, mapType, mapReference);
			case "keys": addProjectionForNative(module, name, plan, native, map, mapType, mapReference, true);
			case "values": addProjectionForNative(module, name, plan, native, map, mapType, mapReference, false);
			case "remove": addRemove(module, name, plan, map, mapType, mapReference,
				ensureHelpers(module, functions, plan, mapName));
			case "clear": addClear(module, name, plan, map, mapType, mapReference);
			case "copy": addCopy(module, name, plan, map, mapType, mapReference);
			case "size": module.addFunction(new WasmFunction(name, {parameters: [mapReference], results: [I32]}, [],
				[
					LocalGet(0),
					StructGet(mapType, SIZE),
					Return
				]));
			default: throw new InternalError('Unknown Wasm GC map operation "$operation"');
		};
	}

	/** The storage of a map's keys (`KEYS`) or values (`VALUES`): the map in `mapLocal`, the array of `element`. */
	static function entryData(plan:WasmGcTypePlan, mapType:Int, mapLocal:Int, field:Int,
			element:IrType):Array<WasmInstruction>
		return [
			LocalGet(mapLocal),
			StructGet(mapType, field),
			StructGet(plan.arrayType(element), WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(plan.arrayStorageType(element))})
		];

	/** Whether the entry at the position `entry` leaves on the stack is live. */
	static function liveAt(mapType:Int, mapLocal:Int, plan:WasmGcTypePlan,
			entry:Array<WasmInstruction>):Array<WasmInstruction>
		return [LocalGet(mapLocal), StructGet(mapType, LIVE)].concat(entry).concat([ArrayGet(plan.mapIndexTypeIndex)]);

	public static function projectionName(nativeName:String, outputType:IrType):String
		return '__haxeon_gc_map_projection_${nativeName}_${WasmGcTypePlan.typeKey(outputType)}';

	public static function addProjectionForCall(module:WasmModule, plan:WasmGcTypePlan, native:IrNative, mapName:String,
			operation:String,
			outputType:IrType):Int {
		var map = plan.mapPlan(mapName),
			mapType = plan.mapType(mapName),
			mapReference = Ref({nullable: true, heap: Type(mapType)}),
			keys = operation == "keys";
		if (operation != "keys" && operation != "values")
			throw new InternalError('Wasm GC native ${native.name} is not a map projection');
		return addProjection(module, projectionName(native.name, outputType), plan, map, mapType, mapReference,
			outputType, keys);
	}

	/**
	 * The hash index of a map: an `i32` array whose slots hold an entry position plus one (zero is empty), probed
	 * linearly from the key's hash and sized to at least twice the entry capacity, so it is never more than half full.
	 * Deleting a slot shifts later members of its probe run back, so the index has no tombstones and a lookup stops at
	 * the first empty slot; only live entries are in it.
	 */
	static function ensureHelpers(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			mapName:String):WasmGcMapHelpers {
		var prefix = '__haxeon_gc_map_';
		var map = plan.mapPlan(mapName),
			mapType = plan.mapType(mapName),
			mapReference:WasmValueType = Ref({nullable: true, heap: Type(mapType)}),
			keyArray = plan.arrayType(map.keyType),
			keyStorage = plan.arrayStorageType(map.keyType),
			keyValue = plan.valueType(map.keyType),
			indexType = plan.mapIndexTypeIndex,
			indexReference:WasmValueType = Ref({
				nullable: false,
				heap: Type(indexType)
			}),
			stringEqual = (switch (map.keyType) {
				case Bytes: true;
				default: false;
			}) ? ensureStringEqual(module, functions, plan) : -1;
		/** The key stored at the entry whose position the instructions leave on the stack. */
		function keyAt(mapLocal:Int, entry:Array<WasmInstruction>):Array<WasmInstruction>
			return [
				LocalGet(mapLocal),
				StructGet(mapType, 2),
				StructGet(keyArray, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(keyStorage)})
			].concat(entry).concat([ArrayGet(keyStorage)]);
		function define(name:String, type:WasmFunctionType, locals:Array<WasmLocal>, body:Array<WasmInstruction>):Int {
			var existing = functions.get(name);
			if (existing != null)
				return existing;
			var index = module.addFunction(new WasmFunction(name, type, locals, body));
			functions.set(name, index);
			return index;
		}
		// hash(key): a multiplicative mix for Int keys, FNV-1a over the bytes for String keys, then folded
		var hash = if ((switch (map.keyType) {
			case Bytes: true;
			default: false;
		})) define(prefix + 'hash_' + mapName, {parameters: [keyValue], results: [I32]}, [
			{type: I32},
			{type: I32},
			{type: I32},
			{type: Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})},
			{type: I32}
		], [
			LocalGet(0),
			RefIsNull,
			If(null),
			I32Const(0),
			Return,
			End,
			I32Const(-2128831035),
			LocalSet(1),
			LocalGet(0),
			StructGet(plan.bytesTypeIndex, 0),
			LocalSet(4),
			LocalGet(0),
			StructGet(plan.bytesTypeIndex, 1),
			LocalSet(5),
			LocalGet(0),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(3),
			I32Const(0),
			LocalSet(2),
			Block(null),
			Loop(null),
			LocalGet(2),
			LocalGet(3),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(1),
			LocalGet(4),
			LocalGet(5),
			LocalGet(2),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			I32Xor,
			I32Const(16777619),
			I32Mul,
			LocalSet(1),
			LocalGet(2),
			I32Const(1),
			I32Add,
			LocalSet(2),
			Br(0),
			End,
			End,
			LocalGet(1),
			LocalGet(1),
			I32Const(15),
			I32ShrU,
			I32Xor,
			Return
		]) else define(prefix + 'hash_' + mapName, {
			parameters: [keyValue],
			results: [I32]
		}, [{type: I32}], [
			LocalGet(0),
			I32Const(-1640531535),
			I32Mul,
			LocalSet(1),
			LocalGet(1),
			LocalGet(1),
			I32Const(15),
			I32ShrU,
			I32Xor,
			Return
		]);
		// findSlot(map, key): the index slot holding the key, or -1
		var findSlot = define(prefix + 'find_slot_' + mapName, {parameters: [mapReference, keyValue], results: [I32]},
			[
				{type: indexReference},
				{type: I32},
				{type: I32},
				{type: I32}
			], [
				LocalGet(0),
				StructGet(mapType, 4),
				LocalSet(2),
				LocalGet(2),
				ArrayLen,
				I32Const(1),
				I32Sub,
				LocalSet(3),
				LocalGet(1),
				Call(hash),
				LocalGet(3),
				I32And,
				LocalSet(4),
				Block(null),
				Loop(null),
				LocalGet(2),
				LocalGet(4),
				ArrayGet(indexType),
				LocalSet(5),
				LocalGet(5),
				I32Eqz,
				If(null),
				I32Const(-1),
				Return,
				End
			].concat(keyAt(0, [
				LocalGet(5),
				I32Const(1),
				I32Sub
			]))
			.concat([LocalGet(1)])
			.concat(stringEqual >= 0 ? [Call(stringEqual)] : [I32Eq])
			.concat([
				If(null),
				LocalGet(4),
				Return,
				End,
				LocalGet(4),
				I32Const(1),
				I32Add,
				LocalGet(3),
				I32And,
				LocalSet(4),
				Br(0),
				End,
				End,
				I32Const(-1),
				Return
			]));
		// find(map, key): the entry position, or -1
		var find = define(prefix + 'find_' + mapName, {parameters: [mapReference, keyValue], results: [I32]},
			[{type: I32}], [
				LocalGet(0),
				LocalGet(1),
				Call(findSlot),
				LocalSet(2),
				LocalGet(2),
				I32Const(0),
				I32LtS,
				If(I32),
				I32Const(-1),
				Else,
				LocalGet(0),
				StructGet(mapType, 4),
				LocalGet(2),
				ArrayGet(indexType),
				I32Const(1),
				I32Sub,
				End,
				Return
			]);
		// insertSlot(map, key, entry): records the entry in the first free slot of the key's probe run
		var insertSlot = define(prefix + 'insert_slot_' + mapName, {
			parameters: [mapReference, keyValue, I32],
			results: []
		},
			[
				{type: indexReference},
				{type: I32},
				{type: I32}
			], [
				LocalGet(0),
				StructGet(mapType, 4),
				LocalSet(3),
				LocalGet(3),
				ArrayLen,
				I32Const(1),
				I32Sub,
				LocalSet(4),
				LocalGet(1),
				Call(hash),
				LocalGet(4),
				I32And,
				LocalSet(5),
				Block(null),
				Loop(null),
				LocalGet(3),
				LocalGet(5),
				ArrayGet(indexType),
				I32Eqz,
				BrIf(1),
				LocalGet(5),
				I32Const(1),
				I32Add,
				LocalGet(4),
				I32And,
				LocalSet(5),
				Br(0),
				End,
				End,
				LocalGet(3),
				LocalGet(5),
				LocalGet(2),
				I32Const(1),
				I32Add,
				ArraySet(indexType),
				Return
			]);
		// rebuild(map): a fresh index sized for the current capacity, holding every live entry
		var rebuild = define(prefix + 'rebuild_' + mapName, {parameters: [mapReference], results: []}, [{type: I32}], [
			LocalGet(0),
			LocalGet(0),
			StructGet(mapType, CAPACITY),
			I32Const(1),
			I32Shl,
			ArrayNewDefault(indexType),
			StructSet(mapType, INDEX),
			I32Const(0),
			LocalSet(1),
			Block(null),
			Loop(null),
			LocalGet(1),
			LocalGet(0),
			StructGet(mapType, USED),
			I32LtS,
			I32Eqz,
			BrIf(1)
		].concat(liveAt(mapType, 0, plan, [LocalGet(1)])).concat([
			If(null),
			LocalGet(0)
		]).concat(keyAt(0, [LocalGet(1)])).concat([
			LocalGet(1),
			Call(insertSlot),
			End,
			LocalGet(1),
			I32Const(1),
			I32Add,
			LocalSet(1),
			Br(0),
			End,
			End,
			Return
		]));
		// compact(map, capacity): moves the live entries, in order, into arrays of `capacity` and rebuilds the index; a
		// loop may be walking the map, so its walk record gets the dropped positions
		var valueArray = plan.arrayType(map.valueType),
			valueStorage = plan.arrayStorageType(map.valueType),
			compactBody:Array<WasmInstruction> = [
				LocalGet(0),
				StructGet(mapType, WALK),
				RefIsNull,
				I32Eqz,
				LocalGet(0),
				StructGet(mapType, SIZE),
				LocalGet(0),
				StructGet(mapType, USED),
				I32LtS,
				I32And,
				If(null),
				LocalGet(0),
				StructGet(mapType, USED),
				LocalGet(0),
				StructGet(mapType, SIZE),
				I32Sub,
				ArrayNewDefault(indexType),
				LocalSet(7),
				End
			];
		appendNewArray(compactBody, plan, map.keyType, [LocalGet(1)]);
		compactBody.push(LocalSet(2));
		appendNewArray(compactBody, plan, map.valueType, [LocalGet(1)]);
		compactBody.push(LocalSet(3));
		compactBody = compactBody.concat([
			LocalGet(1),
			ArrayNewDefault(indexType),
			LocalSet(4),
			I32Const(0),
			LocalSet(5),
			I32Const(0),
			LocalSet(6),
			Block(null),
			Loop(null),
			LocalGet(5),
			LocalGet(0),
			StructGet(mapType, USED),
			I32LtS,
			I32Eqz,
			BrIf(1)
		]).concat(liveAt(mapType, 0, plan, [LocalGet(5)])).concat([
			If(null),
			LocalGet(2),
			StructGet(keyArray, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(keyStorage)}),
			LocalGet(6)
		]).concat(entryData(plan, mapType, 0, KEYS, map.keyType)).concat([
			LocalGet(5),
			ArrayGet(keyStorage),
			ArraySet(keyStorage),
			LocalGet(3),
			StructGet(valueArray, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(valueStorage)}),
			LocalGet(6)
		]).concat(entryData(plan, mapType, 0, VALUES, map.valueType)).concat([
			LocalGet(5),
			ArrayGet(valueStorage),
			ArraySet(valueStorage),
			LocalGet(4),
			LocalGet(6),
			I32Const(1),
			ArraySet(indexType),
			LocalGet(6),
			I32Const(1),
			I32Add,
			LocalSet(6),
			Else,
			LocalGet(7),
			RefIsNull,
			I32Eqz,
			If(null),
			LocalGet(7),
			LocalGet(8),
			LocalGet(5),
			ArraySet(indexType),
			LocalGet(8),
			I32Const(1),
			I32Add,
			LocalSet(8),
			End,
			End,
			LocalGet(5),
			I32Const(1),
			I32Add,
			LocalSet(5),
			Br(0),
			End,
			End,
			LocalGet(7),
			RefIsNull,
			I32Eqz,
			If(null)
		]).concat(recordMove(plan, mapType, 0, [LocalGet(7)])).concat([
			End,
			LocalGet(0),
			LocalGet(1),
			StructSet(mapType, CAPACITY),
			LocalGet(0),
			LocalGet(2),
			StructSet(mapType, KEYS),
			LocalGet(0),
			LocalGet(3),
			StructSet(mapType, VALUES),
			LocalGet(0),
			LocalGet(4),
			StructSet(mapType, LIVE),
			LocalGet(0),
			LocalGet(6),
			StructSet(mapType, USED),
			LocalGet(0),
			Call(rebuild),
			Return
		]);
		var compact = define(prefix + 'compact_' + mapName, {parameters: [mapReference, I32], results: []}, [
			{type: Ref({nullable: false, heap: Type(keyArray)})},
			{type: Ref({nullable: false, heap: Type(valueArray)})},
			{type: indexReference},
			{type: I32},
			{type: I32},
			{type: Ref({nullable: true, heap: Type(indexType)})},
			{type: I32}
		], compactBody);
		// removeSlot(map, slot): empties the slot and moves back every later member of its probe run that would
		// otherwise become unreachable
		var removeSlot = define(prefix + 'remove_slot_' + mapName, {parameters: [mapReference, I32], results: []}, [
			{type: indexReference},
			{type: I32},
			{type: I32},
			{type: I32},
			{type: I32},
			{type: I32}
		], [
			LocalGet(0),
			StructGet(mapType, 4),
			LocalSet(2),
			LocalGet(2),
			ArrayLen,
			I32Const(1),
			I32Sub,
			LocalSet(3),
			LocalGet(1),
			LocalSet(4),
			LocalGet(4),
			LocalSet(5),
			Block(null),
			Loop(null),
			LocalGet(5),
			I32Const(1),
			I32Add,
			LocalGet(3),
			I32And,
			LocalSet(5),
			LocalGet(2),
			LocalGet(5),
			ArrayGet(indexType),
			LocalSet(6),
			LocalGet(6),
			I32Eqz,
			BrIf(1)
		].concat(keyAt(0, [
			LocalGet(6),
			I32Const(1),
			I32Sub
		])).concat([
			Call(hash),
			LocalGet(3),
			I32And,
			LocalSet(7),
			// the member stays when its home slot lies cyclically in (hole, here]
			LocalGet(4),
			LocalGet(5),
			I32LeS,
			If(I32),
			LocalGet(4),
			LocalGet(7),
			I32LtS,
			LocalGet(7),
			LocalGet(5),
			I32LeS,
			I32And,
			Else,
			LocalGet(4),
			LocalGet(7),
			I32LtS,
			LocalGet(7),
			LocalGet(5),
			I32LeS,
			I32Or,
			End,
			I32Eqz,
			If(null),
			LocalGet(2),
			LocalGet(4),
			LocalGet(6),
			ArraySet(indexType),
			LocalGet(5),
			LocalSet(4),
			End,
			Br(0),
			End,
			End,
			LocalGet(2),
			LocalGet(4),
			I32Const(0),
			ArraySet(indexType),
			Return
		]));
		return {
			hash: hash,
			findSlot: findSlot,
			find: find,
			insertSlot: insertSlot,
			rebuild: rebuild,
			removeSlot: removeSlot,
			compact: compact
		};
	}

	static function ensureStringEqual(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan):Int {
		var name = "__haxeon_gc_bytes_equal", result = functions.get(name);
		if (result != null)
			return result;
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			RefIsNull,
			LocalGet(1),
			RefIsNull,
			I32Or,
			If(I32),
			LocalGet(0),
			LocalGet(1),
			RefEq,
			Else,
			LocalGet(0),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(2),
			LocalGet(1),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(3),
			LocalGet(2),
			LocalGet(3),
			I32Eq,
			LocalSet(5),
			I32Const(0),
			LocalSet(4),
			Block(null),
			Loop(null),
			// Unequal lengths end the scan at once, before it can index past the shorter key.
			LocalGet(4),
			LocalGet(2),
			I32LtS,
			LocalGet(5),
			I32And,
			I32Eqz,
			BrIf(1),
			LocalGet(0),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(0),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(4),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			LocalGet(1),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(1),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(4),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			I32Eq,
			I32Eqz,
			If(null),
			I32Const(0),
			LocalSet(5),
			Br(2),
			End,
			LocalGet(4),
			I32Const(1),
			I32Add,
			LocalSet(4),
			Br(0),
			End,
			End,
			LocalGet(5),
			End,
			Return
		];
		result = module.addFunction(new WasmFunction(name, {
			parameters: [plan.valueType(Bytes), plan.valueType(Bytes)],
			results: [I32]
		},
			[
				{type: I32},
				{type: I32},
				{type: I32},
				{type: I32}
			], body));
		functions.set(name, result);
		return result;
	}

	static function addAlloc(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType):Int {
		var body:Array<WasmInstruction> = [I32Const(0), I32Const(8)];
		appendNewArray(body, plan, map.keyType, [I32Const(8)]);
		appendNewArray(body, plan, map.valueType, [I32Const(8)]);
		// twice the capacity, a power of two, so the index is never more than half full
		body = body.concat([
			I32Const(16),
			ArrayNewDefault(plan.mapIndexTypeIndex),
			I32Const(0),
			I32Const(8),
			ArrayNewDefault(plan.mapIndexTypeIndex),
			RefNull(Type(plan.mapWalkTypeIndex)),
			StructNew(mapType),
			Return
		]);
		return module.addFunction(new WasmFunction(name, {parameters: [], results: [mapReference]}, [], body));
	}

	/**
	 * Sets the value of a key. A new key goes after the last entry; when there is no room left, the live entries are
	 * compacted first, into arrays twice as large when more than three quarters of the entries are live.
	 */
	static function addSet(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType,
			helpers:WasmGcMapHelpers):Int {
		var keyStorage = plan.arrayStorageType(map.keyType),
			valueStorage = plan.arrayStorageType(map.valueType),
			indexType = plan.mapIndexTypeIndex; // slot 3, entry 4
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			LocalGet(1),
			Call(helpers.findSlot),
			LocalSet(3),
			LocalGet(3),
			I32Const(0),
			I32LtS,
			If(null),
			LocalGet(0),
			StructGet(mapType, USED),
			LocalGet(0),
			StructGet(mapType, CAPACITY),
			I32Eq,
			If(null),
			LocalGet(0),
			LocalGet(0),
			StructGet(mapType, CAPACITY),
			LocalGet(0),
			StructGet(mapType, CAPACITY),
			I32Const(3),
			I32Mul,
			LocalGet(0),
			StructGet(mapType, SIZE),
			I32Const(4),
			I32Mul,
			I32LtS,
			I32Shl,
			Call(helpers.compact),
			End,
			LocalGet(0),
			StructGet(mapType, USED),
			LocalSet(4)
		];
		body = body.concat(entryData(plan, mapType, 0, KEYS, map.keyType)).concat([
			LocalGet(4),
			LocalGet(1),
			ArraySet(keyStorage),
			LocalGet(0),
			StructGet(mapType, LIVE),
			LocalGet(4),
			I32Const(1),
			ArraySet(indexType),
			LocalGet(0),
			LocalGet(4),
			I32Const(1),
			I32Add,
			StructSet(mapType, USED),
			LocalGet(0),
			LocalGet(0),
			StructGet(mapType, SIZE),
			I32Const(1),
			I32Add,
			StructSet(mapType, SIZE),
			LocalGet(0),
			LocalGet(1),
			LocalGet(4),
			Call(helpers.insertSlot),
			Else,
			LocalGet(0),
			StructGet(mapType, INDEX),
			LocalGet(3),
			ArrayGet(indexType),
			I32Const(1),
			I32Sub,
			LocalSet(4),
			End
		]).concat(entryData(plan, mapType, 0, VALUES, map.valueType)).concat([
			LocalGet(4),
			LocalGet(2),
			ArraySet(valueStorage),
			Return
		]);
		return module.addFunction(new WasmFunction(name,
			{
				parameters: [mapReference, plan.valueType(map.keyType), plan.valueType(map.valueType)],
				results: []
			}, [
				{type: I32},
				{type: I32}
			], body));
	}

	static function addExists(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType, find:Int):Int
		return module.addFunction(new WasmFunction(name, {
			parameters: [mapReference, plan.valueType(map.keyType)],
			results: [I32]
		}, [],
			[
				LocalGet(0),
				LocalGet(1),
				Call(find),
				I32Const(-1),
				I32Eq,
				I32Eqz,
				Return
			]));

	/** The value at an entry position, one `index` found or one a walk's `next` gave. */
	static function addValue(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType):Int
		return module.addFunction(new WasmFunction(name, {
			parameters: [mapReference, I32],
			results: [plan.valueType(map.valueType)]
		}, [], entryData(plan, mapType, 0, VALUES, map.valueType).concat([
			LocalGet(1),
			ArrayGet(plan.arrayStorageType(map.valueType)),
			Return
		])));

	/** The key at an entry position a walk's `next` gave. */
	static function addKey(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType):Int
		return module.addFunction(new WasmFunction(name, {
			parameters: [mapReference, I32],
			results: [plan.valueType(map.keyType)]
		}, [], entryData(plan, mapType, 0, KEYS, map.keyType).concat([
			LocalGet(1),
			ArrayGet(plan.arrayStorageType(map.keyType)),
			Return
		])));

	/** walk(map): the map's walk record, taken at the first loop over it. */
	static function addWalk(module:WasmModule, name:String, plan:WasmGcTypePlan, mapType:Int,
			mapReference:WasmValueType):Int
		return module.addFunction(new WasmFunction(name, {
			parameters: [mapReference],
			results: [plan.valueType(Abstract(RuntimeType.MAP_WALK))]
		}, [], [
			LocalGet(0),
			StructGet(mapType, WALK),
			RefIsNull,
			If(null),
			LocalGet(0),
			StructNewDefault(plan.mapWalkTypeIndex),
			StructSet(mapType, WALK),
			End,
			LocalGet(0),
			StructGet(mapType, WALK),
			Return
		]));

	/**
	 * next(map, record, from, end): the first live entry position from `from` up to `end`; -1 when none is left, -2 when
	 * the map moved its entries since the walk took `record`.
	 */
	static function addNext(module:WasmModule, name:String, plan:WasmGcTypePlan, mapType:Int,
			mapReference:WasmValueType):Int
		return module.addFunction(new WasmFunction(name, {
			parameters: [mapReference, plan.valueType(Abstract(RuntimeType.MAP_WALK)), I32, I32],
			results: [I32]
		}, [], [
			LocalGet(0),
			StructGet(mapType, WALK),
			LocalGet(1),
			RefCast({nullable: true, heap: Type(plan.mapWalkTypeIndex)}),
			RefEq,
			I32Eqz,
			If(null),
			I32Const(-2),
			Return,
			End,
			Block(null),
			Loop(null),
			LocalGet(2),
			LocalGet(3),
			I32LtS,
			I32Eqz,
			BrIf(1)
		].concat(liveAt(mapType, 0, plan, [LocalGet(2)])).concat([
			If(null),
			LocalGet(2),
			Return,
			End,
			LocalGet(2),
			I32Const(1),
			I32Add,
			LocalSet(2),
			Br(0),
			End,
			End,
			I32Const(-1),
			Return
		])));

	/**
	 * Records in the walk record of the map in `mapLocal`, if a loop took one, that the map moved its entries: the
	 * positions `drops` leaves (an i32 array, or null for every position), and a new record that becomes the map's.
	 */
	static function recordMove(plan:WasmGcTypePlan, mapType:Int, mapLocal:Int,
			drops:Array<WasmInstruction>):Array<WasmInstruction> {
		var walkType = plan.mapWalkTypeIndex;
		return [
			LocalGet(mapLocal),
			StructGet(mapType, WALK),
			RefIsNull,
			I32Eqz,
			If(null),
			LocalGet(mapLocal),
			StructGet(mapType, WALK)
		].concat(drops).concat([
			StructSet(walkType, WALK_DROPS),
			LocalGet(mapLocal),
			StructGet(mapType, WALK),
			StructNewDefault(walkType),
			StructSet(walkType, WALK_NEXT),
			LocalGet(mapLocal),
			LocalGet(mapLocal),
			StructGet(mapType, WALK),
			StructGet(walkType, WALK_NEXT),
			StructSet(mapType, WALK),
			End
		]);
	}

	/**
	 * The runtime's walk record operation `operation` (`RuntimeType.WALK_PREFIX`), under the native name `name`. A record
	 * is a struct of the successor and the dropped positions, null for every position; a map's own operations record its
	 * moves the same way (`recordMove`).
	 */
	public static function addWalkFunction(module:WasmModule, plan:WasmGcTypePlan, name:String, operation:String):Int {
		var walkType = plan.mapWalkTypeIndex,
			indexType = plan.mapIndexTypeIndex,
			record = plan.valueType(Abstract(RuntimeType.MAP_WALK)),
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

	static function addGet(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType, find:Int):Int {
		var valueArray = plan.arrayType(map.valueType),
			valueStorage = plan.arrayStorageType(map.valueType),
			body:Array<WasmInstruction> = [
				LocalGet(0),
				LocalGet(1),
				Call(find),
				LocalSet(2),
				LocalGet(2),
				I32Const(-1),
				I32Eq,
				If(null),
				RefNull(Any),
				Return,
				End,
				LocalGet(0),
				StructGet(mapType, 3),
				StructGet(valueArray, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(valueStorage)
				}),
				LocalGet(2),
				ArrayGet(valueStorage)
			],
			resultType:WasmValueType = Ref({
				nullable: true,
				heap: Any
			});
		if ((switch (map.valueType) {
			case I32: true;
			default: false;
		}) || (switch (map.valueType) {
			case Bool: true;
			default: false;
		}) || (switch (map.valueType) {
			case I64: true;
			default: false;
		}) || (switch (map.valueType) {
			case F64: true;
			default: false;
		}))
			body.push(StructNew(plan.boxedPrimitiveType(map.valueType)));
		body.push(Return);
		return module.addFunction(new WasmFunction(name, {
			parameters: [mapReference, plan.valueType(map.keyType)],
			results: [resultType]
		}, [{type: I32}],
			body));
	}

	/**
	 * A new map with the same entries, tombstones included: arrays of the source's capacity, no rehash. No loop walks the
	 * copy yet.
	 */
	static function addCopy(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType):Int {
		var keyArray = plan.arrayType(map.keyType),
			valueArray = plan.arrayType(map.valueType),
			keyStorage = plan.arrayStorageType(map.keyType),
			valueStorage = plan.arrayStorageType(map.valueType),
			indexType = plan.mapIndexTypeIndex,
			body:Array<WasmInstruction> = [];
		appendNewArray(body, plan, map.keyType, [LocalGet(0), StructGet(mapType, CAPACITY)]);
		body.push(LocalSet(1));
		appendNewArray(body, plan, map.valueType, [LocalGet(0), StructGet(mapType, CAPACITY)]);
		body.push(LocalSet(2));
		appendArrayCopy(body, keyStorage, [
			LocalGet(1),
			StructGet(keyArray, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(keyStorage)})
		], [I32Const(0)], entryData(plan, mapType, 0, KEYS, map.keyType), [I32Const(0)], [
			LocalGet(0),
			StructGet(mapType, USED)
		]);
		appendArrayCopy(body, valueStorage, [
			LocalGet(2),
			StructGet(valueArray, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(valueStorage)})
		], [I32Const(0)], entryData(plan, mapType, 0, VALUES, map.valueType), [I32Const(0)], [
			LocalGet(0),
			StructGet(mapType, USED)
		]);
		/** A copy of the `field` array of i32 (the index or the live flags) in the local `into`. */
		function copyInts(field:Int, into:Int):Void
			body = body.concat([
				LocalGet(0),
				StructGet(mapType, field),
				ArrayLen,
				ArrayNewDefault(indexType),
				LocalSet(into),
				LocalGet(into),
				I32Const(0),
				LocalGet(0),
				StructGet(mapType, field),
				I32Const(0),
				LocalGet(0),
				StructGet(mapType, field),
				ArrayLen,
				ArrayCopy(indexType, indexType)
			]);
		copyInts(INDEX, 3);
		copyInts(LIVE, 4);
		body = body.concat([
			LocalGet(0),
			StructGet(mapType, USED),
			LocalGet(0),
			StructGet(mapType, CAPACITY),
			LocalGet(1),
			LocalGet(2),
			LocalGet(3),
			LocalGet(0),
			StructGet(mapType, SIZE),
			LocalGet(4),
			RefNull(Type(plan.mapWalkTypeIndex)),
			StructNew(mapType),
			Return
		]);
		return module.addFunction(new WasmFunction(name, {parameters: [mapReference], results: [mapReference]}, [
			{type: Ref({nullable: false, heap: Type(keyArray)})},
			{type: Ref({nullable: false, heap: Type(valueArray)})},
			{type: Ref({nullable: false, heap: Type(indexType)})},
			{type: Ref({nullable: false, heap: Type(indexType)})}
		], body));
	}

	static function addClear(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType):Int {
		var body:Array<WasmInstruction> = [
			I32Const(0),
			LocalSet(1),
			Block(null),
			Loop(null),
			LocalGet(1),
			LocalGet(0),
			StructGet(mapType, USED),
			I32LtS,
			I32Eqz,
			BrIf(1)
		];
		appendMapArrayDefault(body, plan, mapType, KEYS, map.keyType, [LocalGet(1)]);
		appendMapArrayDefault(body, plan, mapType, VALUES, map.valueType, [LocalGet(1)]);
		body = body.concat([
			LocalGet(0),
			StructGet(mapType, LIVE),
			LocalGet(1),
			I32Const(0),
			ArraySet(plan.mapIndexTypeIndex),
			LocalGet(1),
			I32Const(1),
			I32Add,
			LocalSet(1),
			Br(0),
			End,
			End,
			LocalGet(0),
			I32Const(0),
			StructSet(mapType, USED),
			LocalGet(0),
			I32Const(0),
			StructSet(mapType, SIZE)
		]).concat(recordMove(plan, mapType, 0, [RefNull(Type(plan.mapIndexTypeIndex))])).concat([
			// an index of the same length with every slot empty
			LocalGet(0),
			LocalGet(0),
			StructGet(mapType, INDEX),
			ArrayLen,
			ArrayNewDefault(plan.mapIndexTypeIndex),
			StructSet(mapType, INDEX),
			Return
		]);
		return module.addFunction(new WasmFunction(name, {parameters: [mapReference], results: []}, [{type: I32}],
			body));
	}

	static function addProjectionForNative(module:WasmModule, name:String, plan:WasmGcTypePlan, native:IrNative,
			map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType, keys:Bool):Int {
		return addProjection(module, name, plan, map, mapType, mapReference, native.result, keys);
	}

	/** The live keys or values, in order, in a new array of `outputType`. */
	static function addProjection(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan,
			mapType:Int, mapReference:WasmValueType,
			outputType:IrType, keys:Bool):Int {
		var element = switch outputType {
			case Array(element): element;
			default: throw new InternalError('Wasm GC map projection $name must return an array');
		}, sourceElement = keys ? map.keyType : map.valueType, array = plan.arrayType(element),
			storage = plan.arrayStorageType(element), sourceStorage = plan.arrayStorageType(sourceElement),
			mapField = keys ? KEYS : VALUES,
			convert:Array<WasmInstruction> = compiler.ir.verify.IrVerifier.sameType(sourceElement, element)
			? [] : switch plan.valueType(element) {
			case Ref(reference): [RefCast(reference)];
			default: throw new InternalError('Wasm GC map projection $name changes between incompatible storage types');
		};
		// output 1, entry 2, next output position 3
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			StructGet(mapType, SIZE),
			LocalGet(0),
			StructGet(mapType, SIZE),
			I32Const(8),
			I32Add,
			ArrayNewDefault(storage),
			I32Const(plan.runtimeTypeIds.id(element)),
			StructNew(array),
			LocalSet(1),
			I32Const(0),
			LocalSet(2),
			I32Const(0),
			LocalSet(3),
			Block(null),
			Loop(null),
			LocalGet(2),
			LocalGet(0),
			StructGet(mapType, USED),
			I32LtS,
			I32Eqz,
			BrIf(1)
		].concat(liveAt(mapType, 0, plan, [LocalGet(2)])).concat([
			If(null),
			LocalGet(1),
			StructGet(array, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storage)}),
			LocalGet(3)
		]).concat(entryData(plan, mapType, 0, mapField, sourceElement)).concat([
			LocalGet(2),
			ArrayGet(sourceStorage)
		])
			.concat(convert)
			.concat([
				ArraySet(storage),
				LocalGet(3),
				I32Const(1),
				I32Add,
				LocalSet(3),
				End,
				LocalGet(2),
				I32Const(1),
				I32Add,
				LocalSet(2),
				Br(0),
				End,
				End,
				LocalGet(1),
				Return
			]);
		return module.addFunction(new WasmFunction(name, {
			parameters: [mapReference],
			results: [plan.valueType(outputType)]
		},
			[
				{type: Ref({nullable: false, heap: Type(array)})},
				{type: I32},
				{type: I32}
			], body));
	}

	/** Removes a key. Its entry stays where it is as a tombstone until an insertion compacts, so no other entry moves. */
	static function addRemove(module:WasmModule, name:String, plan:WasmGcTypePlan, map:WasmGcMapTypePlan, mapType:Int,
			mapReference:WasmValueType,
			helpers:WasmGcMapHelpers):Int {
		var indexType = plan.mapIndexTypeIndex;
		// slot 2, removed entry 3
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			LocalGet(1),
			Call(helpers.findSlot),
			LocalSet(2),
			LocalGet(2),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			StructGet(mapType, INDEX),
			LocalGet(2),
			ArrayGet(indexType),
			I32Const(1),
			I32Sub,
			LocalSet(3),
			LocalGet(0),
			LocalGet(2),
			Call(helpers.removeSlot)
		];
		appendMapArrayDefault(body, plan, mapType, KEYS, map.keyType, [LocalGet(3)]);
		appendMapArrayDefault(body, plan, mapType, VALUES, map.valueType, [LocalGet(3)]);
		body = body.concat([
			LocalGet(0),
			StructGet(mapType, LIVE),
			LocalGet(3),
			I32Const(0),
			ArraySet(indexType),
			LocalGet(0),
			LocalGet(0),
			StructGet(mapType, SIZE),
			I32Const(1),
			I32Sub,
			StructSet(mapType, SIZE),
			I32Const(1),
			Return
		]);
		return module.addFunction(new WasmFunction(name, {
			parameters: [mapReference, plan.valueType(map.keyType)],
			results: [I32]
		}, [
			{type: I32},
			{type: I32}
		], body));
	}

	static function appendMapArrayDefault(body:Array<WasmInstruction>, plan:WasmGcTypePlan, mapType:Int, mapField:Int,
			element:IrType,
			index:Array<WasmInstruction>):Void {
		var arrayType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element);
		body.push(LocalGet(0));
		body.push(StructGet(mapType, mapField));
		body.push(StructGet(arrayType, WasmGcTypePlan.arrayDataFieldIndex()));
		body.push(RefCast({nullable: false, heap: Type(storageType)}));
		for (instruction in index)
			body.push(instruction);
		switch plan.valueType(element) {
			case I32:
				body.push(I32Const(0));
			case I64:
				body.push(I64Const(0));
			case F64:
				body.push(F64Const(0));
			case Ref(reference):
				body.push(RefNull(reference.heap));
			case F32:
				throw new InternalError('Unsupported f32 Wasm GC map element $element');
		}
		body.push(ArraySet(storageType));
	}

	static function appendNewArray(body:Array<WasmInstruction>, plan:WasmGcTypePlan, element:IrType,
			capacity:Array<WasmInstruction>):Void {
		for (instruction in capacity)
			body.push(instruction);
		for (instruction in capacity)
			body.push(instruction);
		body.push(I32Const(8));
		body.push(I32Add);
		body.push(ArrayNewDefault(plan.arrayStorageType(element)));
		body.push(I32Const(plan.runtimeTypeIds.id(element)));
		body.push(StructNew(plan.arrayType(element)));
	}

	static function appendArrayCopy(body:Array<WasmInstruction>, storage:Int, destination:Array<WasmInstruction>,
			destinationIndex:Array<WasmInstruction>,
			source:Array<WasmInstruction>, sourceIndex:Array<WasmInstruction>, length:Array<WasmInstruction>):Void {
		for (instruction in destination)
			body.push(instruction);
		for (instruction in destinationIndex)
			body.push(instruction);
		for (instruction in source)
			body.push(instruction);
		for (instruction in sourceIndex)
			body.push(instruction);
		for (instruction in length)
			body.push(instruction);
		body.push(ArrayCopy(storage, storage));
	}
}

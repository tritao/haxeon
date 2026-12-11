package compiler.backend.wasm.linear;

import compiler.core.InternalError;
import compiler.ir.model.Ir.IrType;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.runtime.RuntimeType;

/**
 * Specialized Haxe maps on wasm32 (`__map_<map>_<operation>` natives), named like `map_string_i32` for their key and
 * value storage.
 *
 * A map's header holds how many entries it used, how many are live, its capacity, its backing block and its walk
 * record (`WasmLayout.MAP_*`). The block starts with the entries in insertion order (key at 0, value at
 * `valueOffset`, a live flag at `liveOffset`, `entrySize` bytes each), which the collector traces up to the used
 * count. After room for `capacity` entries comes the hash index: `2 * capacity` i32 slots, each an entry position
 * plus one or zero when empty, probed linearly from the key's hash. Capacity is a power of two, so the index is never
 * more than half full and its mask is `2 * capacity - 1`.
 *
 * A loop over a map walks the entries where they are (ADR 0029). Removing a key empties its index slot, shifting later
 * members of the slot's probe run back, and leaves its entry in place, zeroed, as a tombstone, so no entry moves. An
 * insertion that finds the entries full compacts the live ones, in order, into a new block, twice as large when more
 * than three quarters are live; a loop walking the map finds the dropped positions in its walk record.
 */
class WasmLinearMaps {
	static inline final INITIAL_CAPACITY = 8;
	static inline final HELPER_PREFIX = "__haxeon_map_";
	static final HELPERS = ["find_slot", "find", "insert_slot", "remove_slot", "rebuild", "hash"];

	/** The runtime type of a map's walk record, which the collector traces (`WasmLinearGc`). */
	public static final MAP_WALK_TYPE:IrType = Abstract(RuntimeType.MAP_WALK);

	/**
	 * The runtime function `name` (a map native whose symbol is `symbol`, a walk record operation or a map helper), or
	 * null for none.
	 */
	public static function define(context:WasmLinearContext, name:String, symbol:String):Null<Int> {
		var parts = WasmModuleSupport.mapNativeParts(symbol);
		if (parts != null)
			return defineOperation(context, name, parts.mapName, parts.operation);
		var walkOperation = RuntimeType.walkOperation(symbol);
		if (walkOperation != null)
			return defineWalk(context, name, walkOperation);
		if (!StringTools.startsWith(symbol, HELPER_PREFIX))
			return null;
		var rest = symbol.substr(HELPER_PREFIX.length);
		for (helper in HELPERS)
			if (StringTools.startsWith(rest, helper + "_map_"))
				return defineHelper(context, name, helper, rest.substr(helper.length + 1));
		return null;
	}

	static function helper(context:WasmLinearContext, helper:String, mapName:String):Int
		return context.runtimeFunction(HELPER_PREFIX + helper + "_" + mapName);

	public static function keyTypeOf(mapName:String):IrType
		return StringTools.startsWith(mapName, "map_string_") ? Bytes : I32;

	public static function valueTypeOf(mapName:String):IrType
		return if (StringTools.endsWith(mapName,
			"_i32")) I32;
	else if (StringTools.endsWith(mapName,
		"_i64")) I64;
	else if (StringTools.endsWith(mapName,
		"_bool")) Bool;
	else if (StringTools.endsWith(mapName,
		"_f64")) F64;
	else if (StringTools.endsWith(mapName,
		"_bytes")) Bytes;
	else if (StringTools.endsWith(mapName, "_ref")) Dyn;
	else throw new InternalError('Unknown Wasm map value ABI "$mapName"');

	/** Whether a map's values take 8 bytes, which puts them after the key and the live flag. */
	static function wideValue(valueType:IrType):Bool
		return switch valueType {
			case F64, I64: true;
			default: false;
		};

	/** An entry: its key at 0, its value, and a flag that is 1 while it is live and 0 once it is a tombstone. */
	public static function entrySizeOf(valueType:IrType):Int
		return wideValue(valueType) ? 16 : 12;

	public static function valueOffsetOf(valueType:IrType):Int
		return wideValue(valueType) ? 8 : 4;

	public static function liveOffsetOf(valueType:IrType):Int
		return wideValue(valueType) ? 4 : 8;

	public static function loadValue(type:IrType, offset:Int):WasmInstruction
		return (switch (type) {
			case F64: true;
			default: false;
		}) ? F64Load(offset) : (switch (type) {
			case I64: true;
			default: false;
		}) ? I64Load(offset) : I32Load(offset);

	static function storeValue(type:IrType, offset:Int):WasmInstruction
		return (switch (type) {
			case F64: true;
			default: false;
		}) ? F64Store(offset) : (switch (type) {
			case I64: true;
			default: false;
		}) ? I64Store(offset) : I32Store(offset);

	/** Bytes of a backing block for `capacity` entries and their index. */
	static function blockBytes(capacity:Int, entrySize:Int):Int
		return capacity * (entrySize + 8);

	/** The address of entry `entry`'s key, `entry` being instructions that leave its position. */
	static function entryAt(map:Int, entry:Array<WasmInstruction>, entrySize:Int):Array<WasmInstruction>
		return [LocalGet(map), I32Load(WasmLayout.MAP_ENTRIES_OFFSET)].concat(entry).concat([
			I32Const(entrySize),
			I32Mul,
			I32Add
		]);

	/** The first index slot's address: right after room for `capacity` entries. */
	static function slotsOf(map:Int, entrySize:Int):Array<WasmInstruction>
		return [
			LocalGet(map),
			I32Load(WasmLayout.MAP_ENTRIES_OFFSET),
			LocalGet(map),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Const(entrySize),
			I32Mul,
			I32Add
		];

	/** `2 * capacity - 1`, the slot mask. */
	static function maskOf(map:Int):Array<WasmInstruction>
		return [
			LocalGet(map),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Const(1),
			I32Shl,
			I32Const(1),
			I32Sub
		];

	/** The address of slot `slot` among the slots starting at `slots`. */
	static function slotAt(slots:Int, slot:Int):Array<WasmInstruction>
		return [LocalGet(slots), LocalGet(slot), I32Const(2), I32Shl, I32Add];

	static function isString(keyType:IrType):Bool
		return switch keyType {
			case Bytes: true;
			default: false;
		};

	static function defineHelper(context:WasmLinearContext, name:String, helperName:String, mapName:String):Int {
		var module = context.module,
			keyType = keyTypeOf(mapName),
			key = WasmModuleSupport.requireValueType(keyType),
			entrySize = entrySizeOf(valueTypeOf(mapName)),
			liveOffset = liveOffsetOf(valueTypeOf(mapName)),
			stringKey = isString(keyType);
		function add(parameters:Array<WasmValueType>, results:Array<WasmValueType>, localCount:Int,
				body:Array<WasmInstruction>):Int
			return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: parameters, results: results},
				[for (_ in 0...localCount) {type: I32}], body));
		function keyAt(entry:Array<WasmInstruction>):Array<WasmInstruction>
			return entryAt(0, entry, entrySize).concat([I32Load(0)]);
		var compare:Array<WasmInstruction> = stringKey ? [Call(context.runtimeFunction("__string_equal"))] : [I32Eq];
		return switch helperName {
			// hash(key): FNV-1a over a String key's UTF-8 bytes (null hashes to 0), a multiplicative mix of an Int key;
			// then folded, as Wasm GC maps hash
			case "hash" if (stringKey): add([I32], [I32], 3, [
				LocalGet(0),
				I32Eqz,
				If(null),
				I32Const(0),
				Return,
				End,
				I32Const(-2128831035),
				LocalSet(1),
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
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
				LocalGet(0),
				LocalGet(2),
				I32Add,
				I32Load8U(WasmLayout.STRING_DATA_OFFSET),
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
			]);
			case "hash": add([I32], [I32], 1, [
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
			// findSlot(map, key): the slot holding the key, or -1. Locals: slots 2, mask 3, slot 4, its content 5.
			case "find_slot": add([I32, key], [I32], 4, slotsOf(0, entrySize).concat([LocalSet(2)])
				.concat(maskOf(0))
				.concat([
					LocalSet(3),
					LocalGet(1),
					Call(helper(context, "hash", mapName)),
					LocalGet(3),
					I32And,
					LocalSet(4),
					Block(null),
					Loop(null)
				])
				.concat(slotAt(2, 4))
				.concat([
					I32Load(0),
					LocalTee(5),
					I32Eqz,
					If(null),
					I32Const(-1),
					Return,
					End
				])
				.concat(keyAt([LocalGet(5), I32Const(1), I32Sub]))
				.concat([LocalGet(1)])
				.concat(compare)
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
			// find(map, key): the entry position, or -1. Local: slot 2.
			case "find": add([I32, key], [I32], 1, [
				LocalGet(0),
				LocalGet(1),
				Call(helper(context, "find_slot", mapName)),
				LocalTee(2),
				I32Const(0),
				I32LtS,
				If(I32),
				I32Const(-1),
				Else
			].concat(slotsOf(0, entrySize)).concat([
				LocalGet(2),
				I32Const(2),
				I32Shl,
				I32Add,
				I32Load(0),
				I32Const(1),
				I32Sub,
				End,
				Return
			]));
			// insertSlot(map, key, entry): records the entry in the first free slot of the key's probe run.
			// Locals: slots 3, mask 4, slot 5.
			case "insert_slot": add([I32, key, I32], [], 3, slotsOf(0, entrySize).concat([LocalSet(3)])
				.concat(maskOf(0))
				.concat([
					LocalSet(4),
					LocalGet(1),
					Call(helper(context, "hash", mapName)),
					LocalGet(4),
					I32And,
					LocalSet(5),
					Block(null),
					Loop(null)
				])
				.concat(slotAt(3, 5))
				.concat([
					I32Load(0),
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
					End
				])
				.concat(slotAt(3, 5))
				.concat([LocalGet(2), I32Const(1), I32Add, I32Store(0), Return]));
			// removeSlot(map, slot): empties the slot and moves back every later member of its probe run that would
			// otherwise become unreachable. Locals: slots 2, mask 3, hole 4, probe 5, its content 6, its home 7.
			case "remove_slot": add([I32, I32], [], 6, slotsOf(0, entrySize).concat([LocalSet(2)])
				.concat(maskOf(0))
				.concat([
					LocalSet(3),
					LocalGet(1),
					LocalTee(4),
					LocalSet(5),
					Block(null),
					Loop(null),
					LocalGet(5),
					I32Const(1),
					I32Add,
					LocalGet(3),
					I32And,
					LocalSet(5)
				])
				.concat(slotAt(2, 5))
				.concat([I32Load(0), LocalTee(6), I32Eqz, BrIf(1)])
				.concat(keyAt([LocalGet(6), I32Const(1), I32Sub]))
				.concat([
					Call(helper(context, "hash", mapName)),
					LocalGet(3),
					I32And,
					LocalSet(7),
					// the member stays when its home slot lies cyclically in (hole, probe]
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
					If(null)
				])
				.concat(slotAt(2, 4))
				.concat([
					LocalGet(6),
					I32Store(0),
					LocalGet(5),
					LocalSet(4),
					End,
					Br(0),
					End,
					End
				])
				.concat(slotAt(2, 4))
				.concat([I32Const(0), I32Store(0), Return]));
			// rebuild(map): clears the index and records every live entry in it. Local: entry 1.
			case "rebuild": add([I32], [], 1, slotsOf(0, entrySize).concat([
				I32Const(0),
				LocalGet(0),
				I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
				I32Const(3),
				I32Shl,
				MemoryFill,
				I32Const(0),
				LocalSet(1),
				Block(null),
				Loop(null),
				LocalGet(1),
				LocalGet(0),
				I32Load(WasmLayout.MAP_USED_OFFSET),
				I32LtS,
				I32Eqz,
				BrIf(1)
			]).concat(entryAt(0, [LocalGet(1)], entrySize)).concat([
				I32Load(liveOffset),
				If(null),
				LocalGet(0)
			]).concat(keyAt([LocalGet(1)])).concat([
				LocalGet(1),
				Call(helper(context, "insert_slot", mapName)),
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
			default:
				throw new InternalError('Unknown wasm32 map helper "$helperName"');
		};
	}

	static function defineOperation(context:WasmLinearContext, name:String, mapName:String, operation:String):Int {
		var module = context.module,
			allocator = context.allocatorFunction,
			keyType = keyTypeOf(mapName),
			valueType = valueTypeOf(mapName),
			entrySize = entrySizeOf(valueType),
			valueOffset = valueOffsetOf(valueType),
			liveOffset = liveOffsetOf(valueType);
		function find():Int
			return helper(context, "find", mapName);
		function arrayAllocator(elementType:IrType):Int
			return context.runtimeFunction(switch elementType {
				case F64: "__array_alloc_f64";
				case I64: "__array_alloc_i64";
				default: "__array_alloc_i32";
			});
		return switch operation {
			case "alloc": addAlloc(module, name, mapName, entrySize, allocator);
			case "set": addSet(context, name, mapName, keyType, valueType, allocator);
			case "exists": addMapExists(module, name, keyType, find());
			case "get": addMapGet(module, name, keyType, valueType, entrySize, valueOffset, allocator, find());
			case "index": addMapIndex(module, name, keyType, find());
			case "value": addMapValue(module, name, valueType, entrySize, valueOffset);
			case "key": addMapKey(module, name, keyType, entrySize);
			case "walk": addMapWalk(module, name, context.runtimeFunction(RuntimeType.WALK_PREFIX + "new"));
			case "end": module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [], [
				LocalGet(0),
				I32Load(WasmLayout.MAP_USED_OFFSET),
				Return
			]));
			case "next": addMapNext(module, name, entrySize, liveOffset);
			case "keys": addMapProjection(module, name, keyType, entrySize, 0, liveOffset, arrayAllocator(keyType));
			case "values": addMapProjection(module, name, valueType, entrySize, valueOffset, liveOffset,
				arrayAllocator(valueType));
			case "remove": addRemove(context, name, mapName, keyType, entrySize);
			case "clear": addClear(module, name, entrySize,
				context.runtimeFunction(RuntimeType.WALK_PREFIX + "cleared"));
			case "copy": addCopy(module, name, mapName, entrySize, allocator);
			case "size": addMapSize(module, name);
			default: throw new InternalError('Unknown Wasm map operation "$operation"');
		};
	}

	/** Links a fresh backing block (instructions leaving it) to its map's header in `map`, as the collector expects. */
	static function linkBacking(block:Int, map:Int):Array<WasmInstruction>
		return [
			LocalGet(block),
			I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
			I32Sub,
			I32Const(WasmLayout.GC_BLOCK_LINK_OFFSET),
			I32Add,
			LocalGet(map),
			I32Store(0),
			LocalGet(map),
			LocalGet(block),
			I32Store(WasmLayout.MAP_ENTRIES_OFFSET)
		];

	static function addAlloc(module:WasmModule, name:String, mapName:String, entrySize:Int, allocator:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [], results: [I32]}, [
			{type: I32},
			{type: I32}
		], [
			I32Const(WasmLayout.MAP_HEADER_SIZE),
			Call(allocator),
			LocalTee(0),
			I32Const(module.runtimeTypeId(Abstract(mapName))),
			I32Store(0),
			LocalGet(0),
			I32Const(0),
			I32Store(WasmLayout.MAP_USED_OFFSET),
			LocalGet(0),
			I32Const(0),
			I32Store(WasmLayout.MAP_SIZE_OFFSET),
			LocalGet(0),
			I32Const(0),
			I32Store(WasmLayout.MAP_WALK_OFFSET),
			LocalGet(0),
			I32Const(INITIAL_CAPACITY),
			I32Store(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Const(blockBytes(INITIAL_CAPACITY, entrySize)),
			Call(allocator),
			LocalSet(1)
		].concat(linkBacking(1, 0)).concat([
			LocalGet(0),
			Return
		])));

	/**
	 * set(map, key, value): overwrites the value of an existing key, or appends an entry. When the entries are full, the
	 * live ones are compacted first, in order, into a new block, twice as large when more than three quarters of them are
	 * live, and the index is rebuilt; a loop walking the map gets the dropped positions in its walk record. Locals: entry
	 * 3, used 4, new block 5, old block 6, capacity 7, kept 8, position 9, walk record 10, its successor 11, dropped 12.
	 */
	static function addSet(context:WasmLinearContext, name:String, mapName:String, keyType:IrType, valueType:IrType,
			allocator:Int):Int {
		var entrySize = entrySizeOf(valueType),
			valueOffset = valueOffsetOf(valueType),
			liveOffset = liveOffsetOf(valueType),
			type:WasmFunctionType = {
				parameters: [
					I32,
					WasmModuleSupport.requireValueType(keyType),
					WasmModuleSupport.requireValueType(valueType)
				],
				results: []
			};
		function at(block:Int, position:Int):Array<WasmInstruction>
			return [LocalGet(block), LocalGet(position), I32Const(entrySize), I32Mul, I32Add];
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			LocalGet(1),
			Call(helper(context, "find", mapName)),
			LocalTee(3),
			I32Const(0),
			I32LtS,
			I32Eqz,
			If(null)
		].concat(entryAt(0, [LocalGet(3)], entrySize)).concat([
			LocalGet(2),
			storeValue(valueType, valueOffset),
			Return,
			End,
			LocalGet(0),
			I32Load(WasmLayout.MAP_USED_OFFSET),
			LocalTee(4),
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Eq,
			If(null),
			// capacity << (capacity * 3 < size * 4)
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Const(3),
			I32Mul,
			LocalGet(0),
			I32Load(WasmLayout.MAP_SIZE_OFFSET),
			I32Const(4),
			I32Mul,
			I32LtS,
			I32Shl,
			LocalTee(7),
			I32Const(entrySize + 8),
			I32Mul,
			Call(allocator),
			LocalSet(5),
			LocalGet(0),
			I32Load(WasmLayout.MAP_ENTRIES_OFFSET),
			LocalSet(6),
			// A loop may be walking the map: its walk record gets the positions this compaction drops.
			I32Const(0),
			LocalSet(10),
			I32Const(0),
			LocalSet(12),
			LocalGet(0),
			I32Load(WasmLayout.MAP_WALK_OFFSET),
			I32Const(0),
			I32Eq,
			I32Eqz,
			LocalGet(0),
			I32Load(WasmLayout.MAP_SIZE_OFFSET),
			LocalGet(4),
			I32LtS,
			I32And,
			If(null),
			LocalGet(0),
			I32Load(WasmLayout.MAP_WALK_OFFSET),
			LocalTee(10),
			LocalGet(4),
			LocalGet(0),
			I32Load(WasmLayout.MAP_SIZE_OFFSET),
			I32Sub,
			Call(context.runtimeFunction(RuntimeType.WALK_PREFIX + "moved")),
			LocalSet(11),
			End,
			I32Const(0),
			LocalSet(8),
			I32Const(0),
			LocalSet(9),
			Block(null),
			Loop(null),
			LocalGet(9),
			LocalGet(4),
			I32LtS,
			I32Eqz,
			BrIf(1)
		]).concat(at(6, 9)).concat([
			I32Load(liveOffset),
			If(null)
		]).concat(at(5, 8)).concat(at(6, 9)).concat([
			I32Const(entrySize),
			MemoryCopy,
			LocalGet(8),
			I32Const(1),
			I32Add,
			LocalSet(8),
			Else,
			LocalGet(10),
			If(null),
			LocalGet(10),
			LocalGet(12),
			LocalGet(9),
			Call(context.runtimeFunction(RuntimeType.WALK_PREFIX + "drop")),
			LocalGet(12),
			I32Const(1),
			I32Add,
			LocalSet(12),
			End,
			End,
			LocalGet(9),
			I32Const(1),
			I32Add,
			LocalSet(9),
			Br(0),
			End,
			End
		]).concat(linkBacking(5, 0)).concat([
			LocalGet(0),
			LocalGet(7),
			I32Store(WasmLayout.MAP_CAPACITY_OFFSET),
			LocalGet(0),
			LocalGet(8),
			LocalTee(4),
			I32Store(WasmLayout.MAP_USED_OFFSET),
			LocalGet(10),
			If(null),
			LocalGet(0),
			LocalGet(11),
			I32Store(WasmLayout.MAP_WALK_OFFSET),
			End,
			LocalGet(0),
			Call(helper(context, "rebuild", mapName)),
			End
		]).concat(entryAt(0, [LocalGet(4)], entrySize)).concat([
			LocalGet(1),
			I32Store(0)
		])
			.concat(entryAt(0, [LocalGet(4)], entrySize))
			.concat([LocalGet(2), storeValue(valueType, valueOffset)])
			.concat(entryAt(0, [LocalGet(4)], entrySize))
			.concat([
				I32Const(1),
				I32Store(liveOffset),
				LocalGet(0),
				LocalGet(4),
				I32Const(1),
				I32Add,
				I32Store(WasmLayout.MAP_USED_OFFSET),
				LocalGet(0),
				LocalGet(0),
				I32Load(WasmLayout.MAP_SIZE_OFFSET),
				I32Const(1),
				I32Add,
				I32Store(WasmLayout.MAP_SIZE_OFFSET),
				LocalGet(0),
				LocalGet(1),
				LocalGet(4),
				Call(helper(context, "insert_slot", mapName)),
				Return
			]);
		return context.module.addFunction(WasmFunctionBuilder.fromRaw(name, type, [for (_ in 0...10) {type: I32}],
			body));
	}

	/**
	 * remove(map, key): 1 when the key had an entry. The key's index slot is emptied and its entry stays where it is,
	 * zeroed, as a tombstone, so no other entry moves. Locals: slot 2, entry 3.
	 */
	static function addRemove(context:WasmLinearContext, name:String, mapName:String, keyType:IrType,
			entrySize:Int):Int {
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			LocalGet(1),
			Call(helper(context, "find_slot", mapName)),
			LocalTee(2),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			Return,
			End
		].concat(slotsOf(0, entrySize)).concat([
			LocalGet(2),
			I32Const(2),
			I32Shl,
			I32Add,
			I32Load(0),
			I32Const(1),
			I32Sub,
			LocalSet(3),
			LocalGet(0),
			LocalGet(2),
			Call(helper(context, "remove_slot", mapName))
		]).concat(entryAt(0, [LocalGet(3)], entrySize)).concat([
			I32Const(0),
			I32Const(entrySize),
			MemoryFill,
			LocalGet(0),
			LocalGet(0),
			I32Load(WasmLayout.MAP_SIZE_OFFSET),
			I32Const(1),
			I32Sub,
			I32Store(WasmLayout.MAP_SIZE_OFFSET),
			I32Const(1),
			Return
		]);
		return context.module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, WasmModuleSupport.requireValueType(keyType)],
			results: [I32]
		}, [
			{type: I32},
			{type: I32}
		], body));
	}

	/** Removes every key: a loop walking the map finds every position dropped. */
	static function addClear(module:WasmModule, name:String, entrySize:Int, walkCleared:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: []}, [],
			[
				LocalGet(0),
				I32Const(0),
				I32Store(WasmLayout.MAP_USED_OFFSET),
				LocalGet(0),
				I32Const(0),
				I32Store(WasmLayout.MAP_SIZE_OFFSET)
			].concat(slotsOf(0, entrySize)).concat([
				I32Const(0),
				LocalGet(0),
				I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
				I32Const(3),
				I32Shl,
				MemoryFill,
				LocalGet(0),
				I32Load(WasmLayout.MAP_WALK_OFFSET),
				If(null),
				LocalGet(0),
				LocalGet(0),
				I32Load(WasmLayout.MAP_WALK_OFFSET),
				Call(walkCleared),
				I32Store(WasmLayout.MAP_WALK_OFFSET),
				End
			])));

	/**
	 * A new map with the same entries, tombstones included, and index: the header, then the whole backing block copied.
	 * No loop walks the copy yet.
	 */
	static function addCopy(module:WasmModule, name:String, mapName:String, entrySize:Int, allocator:Int):Int {
		// Locals: 0 = source, 1 = new map, 2 = new backing block.
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [
			{type: I32},
			{type: I32}
		], [
			I32Const(WasmLayout.MAP_HEADER_SIZE),
			Call(allocator),
			LocalTee(1),
			I32Const(module.runtimeTypeId(Abstract(mapName))),
			I32Store(0),
			LocalGet(1),
			LocalGet(0),
			I32Load(WasmLayout.MAP_USED_OFFSET),
			I32Store(WasmLayout.MAP_USED_OFFSET),
			LocalGet(1),
			LocalGet(0),
			I32Load(WasmLayout.MAP_SIZE_OFFSET),
			I32Store(WasmLayout.MAP_SIZE_OFFSET),
			LocalGet(1),
			I32Const(0),
			I32Store(WasmLayout.MAP_WALK_OFFSET),
			LocalGet(1),
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Store(WasmLayout.MAP_CAPACITY_OFFSET),
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Const(entrySize + 8),
			I32Mul,
			Call(allocator),
			LocalTee(2),
			LocalGet(0),
			I32Load(WasmLayout.MAP_ENTRIES_OFFSET),
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Const(entrySize + 8),
			I32Mul,
			MemoryCopy
		].concat(linkBacking(2, 1)).concat([
			LocalGet(1),
			Return
		])));
	}

	static function addMapExists(module:WasmModule, name:String, keyType:IrType, find:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, WasmModuleSupport.requireValueType(keyType)],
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

	/** The entry holding a key, or -1: with `value`, a lookup of a scalar value that boxes nothing. */
	static function addMapIndex(module:WasmModule, name:String, keyType:IrType, find:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, WasmModuleSupport.requireValueType(keyType)],
			results: [I32]
		}, [], [
			LocalGet(0),
			LocalGet(1),
			Call(find),
			Return
		]));

	/** The value at an entry position, one `index` found or one a walk's `next` gave. */
	static function addMapValue(module:WasmModule, name:String, valueType:IrType, entrySize:Int, valueOffset:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, I32],
			results: [WasmModuleSupport.requireValueType(valueType)]
		}, [], [
			LocalGet(0),
			I32Load(WasmLayout.MAP_ENTRIES_OFFSET),
			LocalGet(1),
			I32Const(entrySize),
			I32Mul,
			I32Add,
			loadValue(valueType, valueOffset),
			Return
		]));

	static function addMapGet(module:WasmModule, name:String, keyType:IrType, valueType:IrType, entrySize:Int,
			valueOffset:Int, allocator:Int, find:Int):Int {
		var type:WasmFunctionType = {parameters: [I32, WasmModuleSupport.requireValueType(keyType)], results: [I32]},
			builder = new WasmFunctionBuilder(name, type),
			map = builder.parameter("map", 0),
			key = builder.parameter("key", 1),
			index = builder.local("index", I32),
			entries = builder.local("entries", I32),
			result = builder.local("result", I32);
		builder.localGet(map);
		builder.localGet(key);
		builder.call(builder.functionRef(find));
		builder.localSet(index);
		builder.localGet(index);
		builder.i32Const(-1);
		builder.emit(I32Eq);
		builder.ifElse(builder -> {
			builder.i32Const(0);
			builder.localSet(result);
		}, builder -> {
			builder.localGet(map);
			builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
			builder.localSet(entries);
			if ((switch (valueType) {
				case I32: true;
				default: false;
			}) || (switch (valueType) {
				case Bool: true;
				default: false;
			})) {
				builder.i32Const(WasmLayout.DYN_I32_SIZE);
				builder.call(builder.functionRef(allocator));
				builder.localSet(result);
				builder.localGet(result);
				builder.i32Const(module.runtimeTypeId(valueType));
				builder.emit(I32Store(0));
				builder.localGet(result);
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.emit(I32Load(valueOffset));
				builder.emit(I32Store(WasmLayout.DYN_PAYLOAD_OFFSET));
			} else if ((switch (valueType) {
				case F64: true;
				default: false;
			})) {
				builder.i32Const(WasmLayout.DYN_F64_SIZE);
				builder.call(builder.functionRef(allocator));
				builder.localSet(result);
				builder.localGet(result);
				builder.i32Const(module.runtimeTypeId(F64));
				builder.emit(I32Store(0));
				builder.localGet(result);
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.emit(F64Load(valueOffset));
				builder.emit(F64Store(WasmLayout.DYN_PAYLOAD_OFFSET));
			} else if ((switch (valueType) {
				case I64: true;
				default: false;
			})) {
				builder.i32Const(WasmLayout.DYN_I64_SIZE);
				builder.call(builder.functionRef(allocator));
				builder.localSet(result);
				builder.localGet(result);
				builder.i32Const(module.runtimeTypeId(I64));
				builder.emit(I32Store(0));
				builder.localGet(result);
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.emit(I64Load(valueOffset));
				builder.emit(I64Store(WasmLayout.DYN_PAYLOAD_OFFSET));
			} else {
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.emit(loadValue(valueType, valueOffset));
				builder.localSet(result);
			}
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** The live keys or values, in order, in a new array. */
	static function addMapProjection(module:WasmModule, name:String, elementType:IrType, entrySize:Int, valueOffset:Int,
			liveOffset:Int, arrayAllocator:Int):Int {
		var stride = WasmLayout.arrayStride(elementType),
			builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			map = builder.parameter("map", 0),
			array = builder.local("array", I32),
			entries = builder.local("entries", I32),
			index = builder.local("index", I32),
			output = builder.local("output", I32),
			entry = builder.local("entry", I32);
		builder.localGet(map);
		builder.emit(I32Load(WasmLayout.MAP_SIZE_OFFSET));
		builder.call(builder.functionRef(arrayAllocator));
		builder.localSet(array);
		// Allocators are shared by stride; record the projected element type itself.
		builder.localGet(array);
		builder.i32Const(module.runtimeTypeId(WasmLinearArrays.storageElementType(elementType)));
		builder.emit(I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET));
		builder.localGet(map);
		builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
		builder.localSet(entries);
		builder.i32Const(0);
		builder.localSet(index);
		builder.i32Const(0);
		builder.localSet(output);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(map);
				builder.emit(I32Load(WasmLayout.MAP_USED_OFFSET));
				builder.emit(I32LtS);
				builder.emit(I32Eqz);
				builder.emit(BrIf(1));
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.localTee(entry);
				builder.emit(I32Load(liveOffset));
				builder.if_(builder -> {
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(output);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.localGet(entry);
					builder.emit(loadValue(elementType, valueOffset));
					builder.emit(storeValue(elementType, 0));
					builder.localGet(output);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(output);
				});
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(index);
				builder.emit(Br(0));
			});
		});
		builder.localGet(array);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** The key at an entry position a walk's `next` gave. */
	static function addMapKey(module:WasmModule, name:String, keyType:IrType, entrySize:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, I32],
			results: [WasmModuleSupport.requireValueType(keyType)]
		}, [], entryAt(0, [LocalGet(1)], entrySize).concat([
			I32Load(0),
			Return
		])));

	/** walk(map): the map's walk record, taken at the first loop over it. */
	static function addMapWalk(module:WasmModule, name:String, newRecord:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [{type: I32}],
			[
				LocalGet(0),
				I32Load(WasmLayout.MAP_WALK_OFFSET),
				LocalTee(1),
				I32Eqz,
				If(null),
				Call(newRecord),
				LocalSet(1),
				LocalGet(0),
				LocalGet(1),
				I32Store(WasmLayout.MAP_WALK_OFFSET),
				End,
				LocalGet(1),
				Return
			]));

	/**
	 * next(map, record, from, end): the first live entry position from `from` up to `end`; -1 when none is left, -2 when
	 * the map moved its entries since the walk took `record`.
	 */
	static function addMapNext(module:WasmModule, name:String, entrySize:Int, liveOffset:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32, I32], results: [I32]},
			[], [
				LocalGet(0),
				I32Load(WasmLayout.MAP_WALK_OFFSET),
				LocalGet(1),
				I32Eq,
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
			].concat(entryAt(0, [LocalGet(2)], entrySize)).concat([
				I32Load(liveOffset),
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

	static function addMapSize(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [],
			[
				LocalGet(0),
				I32Load(WasmLayout.MAP_SIZE_OFFSET),
				Return
			]));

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

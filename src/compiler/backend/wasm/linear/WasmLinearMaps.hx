package compiler.backend.wasm.linear;

import compiler.core.InternalError;
import compiler.ir.model.Ir.IrType;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;

/**
 * Specialized Haxe maps on wasm32 (`__map_<map>_<operation>` natives), named like `map_string_i32` for their key and
 * value storage.
 *
 * A map's header holds its entry count and capacity and its backing block. The block starts with the entries, dense
 * in insertion order (key at 0, value at `valueOffset`, `entrySize` bytes each), which the collector traces up to the
 * count. After room for `capacity` entries comes the hash index: `2 * capacity` i32 slots, each an entry position
 * plus one or zero when empty, probed linearly from the key's hash. Capacity is a power of two, so the index is never
 * more than half full and its mask is `2 * capacity - 1`. Removing an entry moves the last one into its place and
 * shifts later members of the removed slot's probe run back, as Wasm GC maps do, so there are no tombstones.
 */
class WasmLinearMaps {
	static inline final INITIAL_CAPACITY = 8;
	static inline final HELPER_PREFIX = "__haxeon_map_";
	static final HELPERS = ["find_slot", "find", "insert_slot", "remove_slot", "rebuild", "hash"];

	/** The runtime function `name` (a map native whose symbol is `symbol`, or a map helper), or null for neither. */
	public static function define(context:WasmLinearContext, name:String, symbol:String):Null<Int> {
		var parts = WasmModuleSupport.mapNativeParts(symbol);
		if (parts != null)
			return defineOperation(context, name, parts.mapName, parts.operation);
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

	public static function entrySizeOf(valueType:IrType):Int
		return (switch (valueType) {
			case F64: true;
			default: false;
		}) || (switch (valueType) {
			case I64: true;
			default: false;
		}) ? 16 : 8;

	public static function valueOffsetOf(valueType:IrType):Int
		return (switch (valueType) {
			case F64: true;
			default: false;
		}) || (switch (valueType) {
			case I64: true;
			default: false;
		}) ? 8 : 4;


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
			// rebuild(map): clears the index and records every entry in it. Local: entry 1.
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
				I32Load(WasmLayout.MAP_COUNT_OFFSET),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(0)
			]).concat(keyAt([LocalGet(1)])).concat([
				LocalGet(1),
				Call(helper(context, "insert_slot", mapName)),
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
			valueOffset = valueOffsetOf(valueType);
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
			case "set": addSet(context, name, mapName, keyType, valueType, entrySize, valueOffset, allocator);
			case "exists": addMapExists(module, name, keyType, find());
			case "get": addMapGet(module, name, keyType, valueType, entrySize, valueOffset, allocator, find());
			case "index": addMapIndex(module, name, keyType, find());
			case "value": addMapValue(module, name, valueType, entrySize, valueOffset);
			case "keys": addMapProjection(module, name, keyType, entrySize, 0, allocator, arrayAllocator(keyType));
			case "values": addMapProjection(module, name, valueType, entrySize, valueOffset, allocator,
				arrayAllocator(valueType));
			case "remove": addRemove(context, name, mapName, keyType, entrySize);
			case "clear": addClear(module, name, entrySize);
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
	 * set(map, key, value): overwrites the entry of an existing key, or appends one, doubling the capacity (and
	 * rebuilding the index) when the entries are full. Locals: entry 3, count 4, new block 5.
	 */
	static function addSet(context:WasmLinearContext, name:String, mapName:String, keyType:IrType, valueType:IrType,
			entrySize:Int, valueOffset:Int, allocator:Int):Int {
		var type:WasmFunctionType = {
			parameters: [
				I32,
				WasmModuleSupport.requireValueType(keyType),
				WasmModuleSupport.requireValueType(valueType)
			],
			results: []
		};
		function store(entry:Int):Array<WasmInstruction>
			return entryAt(0, [LocalGet(entry)], entrySize).concat([LocalGet(1), I32Store(0)])
				.concat(entryAt(0, [LocalGet(entry)], entrySize))
				.concat([LocalGet(2), storeValue(valueType, valueOffset)]);
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			LocalGet(1),
			Call(helper(context, "find", mapName)),
			LocalTee(3),
			I32Const(0),
			I32LtS,
			I32Eqz,
			If(null)
		].concat(store(3)).concat([
			Return,
			End,
			LocalGet(0),
			I32Load(WasmLayout.MAP_COUNT_OFFSET),
			LocalTee(4),
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Eq,
			If(null),
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Const(blockBytes(2, entrySize)),
			I32Mul,
			Call(allocator),
			LocalTee(5),
			LocalGet(0),
			I32Load(WasmLayout.MAP_ENTRIES_OFFSET),
			LocalGet(4),
			I32Const(entrySize),
			I32Mul,
			MemoryCopy
		]).concat(linkBacking(5, 0)).concat([
			LocalGet(0),
			LocalGet(4),
			I32Const(1),
			I32Shl,
			I32Store(WasmLayout.MAP_CAPACITY_OFFSET),
			LocalGet(0),
			Call(helper(context, "rebuild", mapName)),
			End
		]).concat(store(4)).concat([
			LocalGet(0),
			LocalGet(4),
			I32Const(1),
			I32Add,
			I32Store(WasmLayout.MAP_COUNT_OFFSET),
			LocalGet(0),
			LocalGet(1),
			LocalGet(4),
			Call(helper(context, "insert_slot", mapName)),
			Return
		]);
		return context.module.addFunction(WasmFunctionBuilder.fromRaw(name, type, [
			{type: I32},
			{type: I32},
			{type: I32}
		],
			body));
	}

	/**
	 * remove(map, key): 1 when the key had an entry. The last entry takes the removed one's place, so removal is
	 * constant time and the entries stay dense. Locals: slot 2, removed entry 3, last entry 4.
	 */
	static function addRemove(context:WasmLinearContext, name:String, mapName:String, keyType:IrType,
			entrySize:Int):Int {
		var findSlot = helper(context, "find_slot", mapName);
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			LocalGet(1),
			Call(findSlot),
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
			I32Load(WasmLayout.MAP_COUNT_OFFSET),
			I32Const(1),
			I32Sub,
			LocalSet(4),
			LocalGet(0),
			LocalGet(2),
			Call(helper(context, "remove_slot", mapName)),
			LocalGet(3),
			LocalGet(4),
			I32Eq,
			I32Eqz,
			If(null)
		]).concat(entryAt(0, [LocalGet(3)], entrySize)).concat(entryAt(0, [LocalGet(4)], entrySize)).concat([
			I32Const(entrySize),
			MemoryCopy
		]).concat(slotsOf(0, entrySize)).concat([
			// The moved key's slot still names the last entry, which holds the same key until the count drops.
			LocalGet(0)
		]).concat(entryAt(0, [LocalGet(3)], entrySize)).concat([
			I32Load(0),
			Call(findSlot),
			I32Const(2),
			I32Shl,
			I32Add,
			LocalGet(3),
			I32Const(1),
			I32Add,
			I32Store(0),
			End,
			LocalGet(0),
			LocalGet(4),
			I32Store(WasmLayout.MAP_COUNT_OFFSET),
			I32Const(1),
			Return
		]);
		return context.module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, WasmModuleSupport.requireValueType(keyType)],
			results: [I32]
		}, [
			{type: I32},
			{type: I32},
			{type: I32}
		], body));
	}

	static function addClear(module:WasmModule, name:String, entrySize:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: []}, [],
			[
				LocalGet(0),
				I32Const(0),
				I32Store(WasmLayout.MAP_COUNT_OFFSET)
			].concat(slotsOf(0, entrySize)).concat([
				I32Const(0),
				LocalGet(0),
				I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
				I32Const(3),
				I32Shl,
				MemoryFill
			])));

	/** A new map with the same entries and index: the header, then the whole backing block copied. */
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
			I32Load(WasmLayout.MAP_COUNT_OFFSET),
			I32Store(WasmLayout.MAP_COUNT_OFFSET),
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

	/** The value of an entry `index` found. */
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

	static function addMapProjection(module:WasmModule, name:String, elementType:IrType, entrySize:Int, valueOffset:Int,
			allocator:Int,
			arrayAllocator:Int):Int {
		var stride = WasmLayout.arrayStride(elementType),
			builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			map = builder.parameter("map", 0),
			array = builder.local("array", I32),
			entries = builder.local("entries", I32),
			index = builder.local("index", I32);
		builder.localGet(map);
		builder.emit(I32Load(WasmLayout.MAP_COUNT_OFFSET));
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
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(map);
				builder.emit(I32Load(WasmLayout.MAP_COUNT_OFFSET));
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(index);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.localGet(entries);
					builder.localGet(index);
					builder.i32Const(entrySize);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(loadValue(elementType, valueOffset));
					builder.emit(storeValue(elementType, 0));
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(index);
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(2)));
			});
		});
		builder.localGet(array);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addMapSize(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [],
			[
				LocalGet(0),
				I32Load(WasmLayout.MAP_COUNT_OFFSET),
				Return
			]));
}

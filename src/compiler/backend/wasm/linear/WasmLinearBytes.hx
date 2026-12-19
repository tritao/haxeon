package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmBytesSupport;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;

/** Linear32 Wasm bytes and struct-buffer runtime primitives, mirroring `gc/WasmGcBytes.hx`. */
class WasmLinearBytes {
	public static function define(context:WasmLinearContext, name:String, symbol:String):Null<Int> {
		var module = context.module,
			allocator = context.allocatorFunction,
			failure = WasmLinearFailure.of(context);
		function bytesDataPointer():Int
			return context.runtimeFunction("__haxeon_bytes_data_pointer");
		return switch symbol {
			case "__haxeon_bytes_data_pointer": addBytesDataPointer(module);
			case "__bytes_alloc": addBytesAlloc(module, name, allocator);
			case "__runtime_ascii_string": addAsciiString(module, name, allocator, failure);
			case "__runtime_set_ascii": addSetAscii(module, name, failure);
			case "__bytes_of_string": addBytesFromString(module, name, allocator);
			case "__bytes_view": addBytesView(module, name, allocator, failure);
			case "structSlice": addBytesSlice(module, name, allocator, bytesDataPointer(), failure);
			case "__bytes_length": addBytesLength(module, name);
			case "__bytes_set_utf8": addBytesSetUtf8(module, name, bytesDataPointer(), failure);
			// -1 outside the bytes, which no byte is: std.bytes.BytesBounds.get throws on it.
			case "__bytes_get": addBytesLoad(module, name, I32, I32Load8U(0), bytesDataPointer(), null, 1, -1);
			case "getU8": addBytesLoad(module, name, I32, I32Load8U(0), bytesDataPointer());
			case "__bytes_try_blit": addBytesBlit(module, name, bytesDataPointer());
			case "getI8": addBytesLoad(module, name, I32, I32Load8S(0), bytesDataPointer());
			case "getU16": addBytesLoad(module, name, I32, I32Load16U(0), bytesDataPointer());
			case "getI16": addBytesLoad(module, name, I32, I32Load16S(0), bytesDataPointer());
			case "getI32": addBytesLoad(module, name, I32, I32Load(0), bytesDataPointer());
			case "getI64": addBytesLoad(module, name, I64, I64Load(0), bytesDataPointer());
			case "getF32": addBytesLoad(module, name, F64, F32Load(0), bytesDataPointer(), [F64PromoteF32]);
			case "getF64": addBytesLoad(module, name, F64, F64Load(0), bytesDataPointer());
			case "setI8", "setU8": addBytesStore(module, name, I32, I32Store8(0), bytesDataPointer());
			case "setI32": addBytesStore(module, name, I32, I32Store(0), bytesDataPointer());
			case "__bytes_try_set": addBytesStore(module, name, I32, I32Store8(0), bytesDataPointer(), null, 1);
			case "setI16", "setU16": addBytesStore(module, name, I32, I32Store16(0), bytesDataPointer());
			case "setI64": addBytesStore(module, name, I64, I64Store(0), bytesDataPointer());
			case "setF32": addBytesStore(module, name, F64, F32Store(0), bytesDataPointer(), [F32DemoteF64]);
			case "setF64": addBytesStore(module, name, F64, F64Store(0), bytesDataPointer());
			case "__bytes_get_data": addBytesData(module, name, bytesDataPointer());
			case "__bytes_to_string": addStringFromBytes(module, name, allocator, bytesDataPointer(), false);
			case "__string_from_bytes": addStringFromBytes(module, name, allocator, bytesDataPointer(), true);
			case "structCopy": addStructCopy(module, name, bytesDataPointer());
			case "structCopyPointer": addStructCopyPointer(module, name, allocator, bytesDataPointer());
			case "structSetBorrowedBytes": addStructSetBorrowedBytes(module, name, bytesDataPointer());
			case "structStorage": addStructStorage(module, name, allocator);
			case "structGetRoots": addStructGetRoots(module, name);
			case "structSetRoots": addStructSetRoots(module, name, failure);
			case "structUtf8Copy": addStructUtf8Copy(module, name, allocator, bytesDataPointer());
			case "structGetPointer": addStructGetPointer(module, name, bytesDataPointer());
			case "structFromLinear": addStructFromLinear(module, name, allocator);
			case "structToLinear": addStructToLinear(module, name, bytesDataPointer());
			// A borrowed native pointer is its address on Wasm32, and a callback handle its table index, the pointer C calls.
			case "nativePointerFromAddress", "nativeCallbackFromIndex", "nativeCallbackIndex", "nativeCallbackPointer":
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [], [
					LocalGet(0),
					Return
				]));
			case "structSetPointer": addStructSetPointer(module, name, bytesDataPointer());
			case "structGetUtf8": addStructGetUtf8(module, name, allocator, bytesDataPointer());
			case "structSetUtf8": addStructSetUtf8(module, name, allocator, bytesDataPointer(), failure);
			default: null;
		};
	}

	static inline function loadBytesLength(bytesLocal:Int):Array<WasmInstruction>
		return [LocalGet(bytesLocal), I32Load(WasmLayout.STRING_LENGTH_OFFSET)];

	/** Allocates a linear `ManagedBytes` block of `lengthExpr` bytes and initializes its header in `resultLocal`. */
	static function allocManagedBytes(module:WasmModule, allocator:Int, lengthExpr:Array<WasmInstruction>,
			resultLocal:Int):Array<WasmInstruction>
		return lengthExpr.concat([
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			Call(allocator),
			LocalSet(resultLocal),
			LocalGet(resultLocal),
			I32Const(module.runtimeTypeId(ManagedBytes)),
			I32Store(0),
			LocalGet(resultLocal)
		]).concat(lengthExpr).concat([
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(resultLocal)
		]).concat(lengthExpr).concat([I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET)]);

	/** Allocates a linear `Bytes` string header of `lengthExpr` bytes into `resultLocal` with `unitsExpr` stored at `STRING_UNITS_OFFSET`. */
	static function allocStringHeader(module:WasmModule, allocator:Int, lengthExpr:Array<WasmInstruction>,
			resultLocal:Int, unitsExpr:Array<WasmInstruction>):Array<WasmInstruction>
		return lengthExpr.concat([
			I32Const(WasmLayout.STRING_BLOCK_OVERHEAD),
			I32Add,
			Call(allocator),
			LocalSet(resultLocal),
			LocalGet(resultLocal),
			I32Const(module.runtimeTypeId(Bytes)),
			I32Store(0),
			LocalGet(resultLocal)
		]).concat(lengthExpr).concat([
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(resultLocal)
		]).concat(unitsExpr).concat([I32Store(WasmLayout.STRING_UNITS_OFFSET)]);

	/** Allocates a linear bytes-view header in `resultLocal`. */
	static function allocBytesView(module:WasmModule, allocator:Int, lengthLocal:Int, ownerLocal:Int,
			dataOffsetExpr:Array<WasmInstruction>, rootsExpr:Array<WasmInstruction>,
			resultLocal:Int):Array<WasmInstruction>
		return [
			I32Const(WasmLayout.BYTES_VIEW_SIZE),
			Call(allocator),
			LocalSet(resultLocal),
			LocalGet(resultLocal),
			I32Const(module.runtimeTypeId(ManagedBytes)),
			I32Store(0),
			LocalGet(resultLocal),
			I32Const(WasmLayout.BYTES_VIEW_MAGIC),
			I32Store(WasmLayout.BYTES_VIEW_MARKER_OFFSET),
			LocalGet(resultLocal),
			LocalGet(lengthLocal),
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(resultLocal),
			LocalGet(lengthLocal),
			I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
			LocalGet(resultLocal),
			LocalGet(ownerLocal),
			I32Store(WasmLayout.BYTES_VIEW_OWNER_OFFSET),
			LocalGet(resultLocal)
		].concat(dataOffsetExpr).concat([
			I32Store(WasmLayout.BYTES_VIEW_DATA_OFFSET),
			LocalGet(resultLocal)
		]).concat(rootsExpr).concat([I32Store(WasmLayout.BYTES_VIEW_ROOTS_OFFSET)]);

	static function addBytesAlloc(module:WasmModule, name:String, allocator:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [{type: I32}],
			allocManagedBytes(module, allocator, [LocalGet(0)], 1).concat([LocalGet(1), Return])));

	/** RuntimeData.asciiString: a string of `length` bytes, laid out as `__runtime_set_ascii` then fills it. */
	static function addAsciiString(module:WasmModule, name:String, allocator:Int, failure:WasmLinearFailure):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [{type: I32}],
			[LocalGet(0), I32Const(0), I32LtS, If(null)]
			.concat(failure.instructions(NegativeByteLength, [I32]))
			.concat([End])
			.concat(allocStringHeader(module, allocator, [LocalGet(0)], 1, [LocalGet(0)]))
			.concat([LocalGet(1), Return])));

	/** RuntimeData.setAscii: one byte of a string `__runtime_ascii_string` made; an index outside it traps. */
	static function addSetAscii(module:WasmModule, name:String, failure:WasmLinearFailure):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: []}, [],
			[
				LocalGet(1),
				I32Const(0),
				I32LtS,
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				LocalGet(1),
				I32LeS,
				I32Or,
				If(null)
			].concat(failure.instructions(BytesOutOfBounds, [])).concat([
				End,
				LocalGet(0),
				LocalGet(1),
				I32Add,
				LocalGet(2),
				I32Store8(WasmLayout.STRING_DATA_OFFSET),
				Return
			])));

	static function addBytesFromString(module:WasmModule, name:String, allocator:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [{type: I32}],
			allocManagedBytes(module, allocator, loadBytesLength(0), 1).concat([
				LocalGet(1),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(0),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				MemoryCopy,
				LocalGet(1),
				Return
			])));

	public static function addBytesLength(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [],
			loadBytesLength(0).concat([Return])));

	static function addBytesDataPointer(module:WasmModule):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw("__haxeon_bytes_data_pointer",
			{parameters: [I32], results: [I32]}, [{type: I32}], [
				LocalGet(0),
				I32Eqz,
				If(null),
				I32Const(0),
				Return,
				End,
				LocalGet(0),
				I32Load(WasmLayout.BYTES_VIEW_MARKER_OFFSET),
				I32Const(WasmLayout.BYTES_VIEW_MAGIC),
				I32Eq,
				If(null),
				LocalGet(0),
				I32Load(WasmLayout.BYTES_VIEW_OWNER_OFFSET),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(0),
				I32Load(WasmLayout.BYTES_VIEW_DATA_OFFSET),
				I32Add,
				LocalSet(1),
				Else,
				LocalGet(0),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalSet(1),
				End,
				LocalGet(1),
				Return
			]));

	static function addBytesData(module:WasmModule, name:String, bytesDataPointer:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [],
			[LocalGet(0), Call(bytesDataPointer), Return]));

	static function addStringFromBytes(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int,
			explicitLength:Bool):Int {
		var builder = new WasmFunctionBuilder(name,
			{parameters: explicitLength ? [I32, I32] : [I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0),
			lengthExpr = explicitLength ? [LocalGet(1)] : loadBytesLength(0),
			result = builder.local("result", I32);
		builder.emitAll(allocStringHeader(module, allocator, lengthExpr, result, [I32Const(0)]));
		builder.emitAll([
			LocalGet(result),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(bytes),
			Call(bytesDataPointer)
		].concat(lengthExpr).concat([MemoryCopy]));
		builder.emitAll(WasmLinearStrings.countUnits(result,
			() -> builder.local("units-" + builder.locals.length, I32)));
		builder.emitAll([LocalGet(result), Return]);
		return module.addFunction(builder.finish());
	}

	/** A load at an offset; with a `checkedWidth`, one that reads 0 outside the bytes, or `outsideI32` for an I32 load. */
	static function addBytesLoad(module:WasmModule, name:String, result:WasmValueType, instruction:WasmInstruction,
			bytesDataPointer:Int, ?after:Array<WasmInstruction>, checkedWidth:Int = 0, outsideI32:Int = 0):Int {
		var body:Array<WasmInstruction> = [];
		if (checkedWidth > 0)
			body = WasmBytesSupport.byteIndexOutside(1, checkedWidth, loadBytesLength(0)).concat([If(null),
				switch result {
					case F64: F64Const(0);
					case I64: I64Const(0);
					default: I32Const(outsideI32);
				},
					Return,
					End]);
		body = body.concat([LocalGet(0), Call(bytesDataPointer), LocalGet(1), I32Add, instruction]);
		if (after != null)
			body = body.concat(after);
		body.push(Return);
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [result]}, [],
			body));
	}

	/**
	 * A store at an offset; with a `checkedWidth`, one that stores nothing outside the bytes and returns whether it stored, for
	 * the caller to throw Haxe's OutsideBounds.
	 */
	static function addBytesStore(module:WasmModule, name:String, valueType:WasmValueType, instruction:WasmInstruction,
			bytesDataPointer:Int, ?before:Array<WasmInstruction>, checkedWidth:Int = 0):Int {
		var body:Array<WasmInstruction> = [];
		if (checkedWidth > 0)
			body = WasmBytesSupport.byteIndexOutside(1, checkedWidth, loadBytesLength(0)).concat([
				If(null),
				I32Const(0),
				Return,
				End
			]);
		body = body.concat([LocalGet(0), Call(bytesDataPointer), LocalGet(1), I32Add, LocalGet(2)]);
		if (before != null)
			body = body.concat(before);
		body.push(instruction);
		if (checkedWidth > 0)
			body.push(I32Const(1));
		body.push(Return);
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, I32, valueType],
			results: checkedWidth > 0 ? [I32] : []
		}, [], body));
	}

	/** Copies a range between two bytes and returns 1, or returns 0 when either range is outside its bytes. */
	static function addBytesBlit(module:WasmModule, name:String, bytesDataPointer:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, I32, I32, I32, I32],
			results: [I32]
		}, [], WasmBytesSupport.byteRangeOutside(1, 4, loadBytesLength(0))
			.concat(WasmBytesSupport.byteRangeOutside(3, 4, loadBytesLength(2)))
			.concat([
				I32Or,
				If(null),
				I32Const(0),
				Return,
				End,
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				I32Add,
				LocalGet(2),
				Call(bytesDataPointer),
				LocalGet(3),
				I32Add,
				LocalGet(4),
				MemoryCopy,
				I32Const(1),
				Return
			])));

	/** Copies the UTF-8 of a string into `bytes` at `position`. */
	static function addBytesSetUtf8(module:WasmModule, name:String, bytesDataPointer:Int,
			failure:WasmLinearFailure):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: []},
			[{type: I32}], loadBytesLength(2).concat([LocalSet(3)])
			.concat(WasmBytesSupport.checkedByteRange(1, 3, loadBytesLength(0),
			failure.instructions(BytesOutOfBounds, [])))
			.concat([
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				I32Add,
				LocalGet(2),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(3),
				MemoryCopy,
				Return
			])));

	static function addBytesSlice(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int,
			failure:WasmLinearFailure):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: [I32]},
			[{type: I32}], WasmBytesSupport.checkedByteRange(1, 2, loadBytesLength(0),
			failure.instructions(BytesOutOfBounds, [I32]))
			.concat(allocManagedBytes(module, allocator, [LocalGet(2)], 3))
			.concat([
				LocalGet(3),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				I32Add,
				LocalGet(2),
				MemoryCopy,
				LocalGet(3),
				Return
			])));

	static function addBytesView(module:WasmModule, name:String, allocator:Int, failure:WasmLinearFailure):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: [I32]},
			[for (_ in 0...4) {type: I32}], WasmBytesSupport.checkedByteRange(1, 2, loadBytesLength(0),
			failure.instructions(BytesOutOfBounds, [I32]))
			.concat([
				LocalGet(0),
				I32Load(WasmLayout.BYTES_VIEW_MARKER_OFFSET),
				I32Const(WasmLayout.BYTES_VIEW_MAGIC),
				I32Eq,
				If(null),
				LocalGet(0),
				I32Load(WasmLayout.BYTES_VIEW_OWNER_OFFSET),
				LocalSet(3),
				LocalGet(0),
				I32Load(WasmLayout.BYTES_VIEW_DATA_OFFSET),
				LocalGet(1),
				I32Add,
				LocalSet(4),
				LocalGet(0),
				I32Load(WasmLayout.BYTES_VIEW_ROOTS_OFFSET),
				LocalSet(5),
				Else,
				LocalGet(0),
				LocalSet(3),
				LocalGet(1),
				LocalSet(4),
				End
			])
			.concat(allocBytesView(module, allocator, 2, 3, [LocalGet(4)], [LocalGet(5)], 6))
			.concat([LocalGet(6), Return])));

	static function addStructCopy(module:WasmModule, name:String, bytesDataPointer:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32, I32], results: []},
			[{type: I32}, {type: I32}], [
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				I32Add,
				LocalSet(4),
				LocalGet(2),
				Call(bytesDataPointer),
				LocalSet(5),
				LocalGet(4),
				LocalGet(5),
				LocalGet(3),
				MemoryCopy,
				Return
			]));

	static function addStructSetBorrowedBytes(module:WasmModule, name:String, bytesDataPointer:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: []}, [], [
			LocalGet(0), Call(bytesDataPointer), LocalGet(1), I32Add,
			LocalGet(2), Call(bytesDataPointer), I32Store(0), Return
		]));

	/**
	 * A structure's storage, able to keep the managed values its pointer fields borrow: plain bytes keep their data
	 * inline and have no slot for them, so the storage is a view of `bytes`, with no roots until generated code sets them.
	 */
	static function addStructStorage(module:WasmModule, name:String, allocator:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]},
			[{type: I32}, {type: I32}], loadBytesLength(0).concat([LocalSet(1)])
			.concat(allocBytesView(module, allocator, 1, 0, [I32Const(0)], [I32Const(0)], 2))
			.concat([LocalGet(2), Return])));

	/** The roots of a structure's storage, or 0 for one without them, or for bytes that are not a view. */
	static function addStructGetRoots(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [], [
			LocalGet(0),
			I32Load(WasmLayout.BYTES_VIEW_MARKER_OFFSET),
			I32Const(WasmLayout.BYTES_VIEW_MAGIC),
			I32Eq,
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Load(WasmLayout.BYTES_VIEW_ROOTS_OFFSET),
			Return
		]));

	/** Sets a structure's roots; its storage is a view (`addStructStorage`, or a slice of one). */
	static function addStructSetRoots(module:WasmModule, name:String, failure:WasmLinearFailure):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: []}, [], [
			LocalGet(0),
			I32Load(WasmLayout.BYTES_VIEW_MARKER_OFFSET),
			I32Const(WasmLayout.BYTES_VIEW_MAGIC),
			I32Eq,
			I32Eqz,
			If(null)
		].concat(failure.instructions(InvalidRootStorage, [])).concat([
			End,
			LocalGet(0),
			LocalGet(1),
			I32Store(WasmLayout.BYTES_VIEW_ROOTS_OFFSET)
		])));

	static function addStructUtf8Copy(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]},
			[{type: I32}, {type: I32}, {type: I32}], loadBytesLength(0).concat([
				LocalSet(1),
				LocalGet(1),
				I32Const(1),
				I32Add,
				LocalSet(2)
			])
			.concat(allocManagedBytes(module, allocator, [LocalGet(2)], 3))
			.concat([
				LocalGet(3),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				MemoryCopy,
				LocalGet(3),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(1),
				I32Add,
				I32Const(0),
				I32Store8(0),
				LocalGet(3),
				Return
			])));

	static function addStructGetPointer(module:WasmModule, name:String, bytesDataPointer:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: [I32]}, [],
			[LocalGet(0), Call(bytesDataPointer), LocalGet(1), I32Add, I32Load(0), Return]));

	/** Copies `size` bytes at a linear address into new Bytes, for HXI callback entries receiving records. */
	static function addStructFromLinear(module:WasmModule, name:String, allocator:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]},
			[{type: I32}], allocManagedBytes(module, allocator, [LocalGet(1)], 2).concat([
				LocalGet(2),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(0),
				LocalGet(1),
				MemoryCopy,
				LocalGet(2),
				Return
			])));

	/** Copies the first `size` bytes of a record to a linear address, for HXI callback entries returning records. */
	static function addStructToLinear(module:WasmModule, name:String, bytesDataPointer:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: []}, [], [
			LocalGet(1),
			LocalGet(0),
			Call(bytesDataPointer),
			LocalGet(2),
			MemoryCopy,
			Return
		]));

	static function addStructSetPointer(module:WasmModule, name:String, bytesDataPointer:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32, I32], results: []}, [],
			[LocalGet(0), Call(bytesDataPointer), LocalGet(1), I32Add, LocalGet(2), I32Store(0), Return]));

	static function addStructSetUtf8(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int,
			failure:WasmLinearFailure):Int {
		// Params: bytes=0, offset=1, input=2, nullable=3. Locals: roots=4, rootIndex=5, length=6, copy=7.
		var rootSlotAddr:Array<WasmInstruction> = [
			LocalGet(4),
			I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
			LocalGet(5),
			I32Const(4),
			I32Mul,
			I32Add
		];
		var body:Array<WasmInstruction> = [
			LocalGet(0),
			I32Load(WasmLayout.BYTES_VIEW_ROOTS_OFFSET),
			LocalSet(4)
		].concat(WasmBytesSupport.checkedStructRootIndex(1, 5, [
			LocalGet(4),
			I32Load(WasmLayout.ARRAY_LENGTH_OFFSET)
		],
			failure.instructions(InvalidRootStorage, [])))
			.concat([LocalGet(2), I32Eqz, If(null), LocalGet(3), I32Eqz, If(null)])
			.concat(failure.instructions(NullAccess, []))
			.concat([End])
			.concat(rootSlotAddr)
			.concat([
				I32Const(0),
				I32Store(0),
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				I32Add,
				I32Const(0),
				I32Store(0),
				Else
			])
			.concat(loadBytesLength(2))
			.concat([LocalSet(6)])
			.concat(allocManagedBytes(module, allocator, [LocalGet(6), I32Const(1), I32Add], 7))
			.concat([
				LocalGet(7),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(2),
				Call(bytesDataPointer),
				LocalGet(6),
				MemoryCopy,
				LocalGet(7),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(6),
				I32Add,
				I32Const(0),
				I32Store8(0)
			])
			.concat(rootSlotAddr)
			.concat([
				LocalGet(7),
				I32Store(0),
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				I32Add,
				LocalGet(7),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				I32Store(0),
				End,
				Return
			]);
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32, I32], results: []},
			[for (_ in 0...4) {type: I32}], body));
	}

	static function addStructGetUtf8(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			value = builder.parameter("value", 0),
			offset = builder.parameter("offset", 1),
			result = builder.parameter("result", 2),
			pointer = builder.local("pointer", I32),
			index = builder.local("index", I32);
		builder.emitAll([
			LocalGet(value),
			Call(bytesDataPointer),
			LocalGet(offset),
			I32Add,
			I32Load(0),
			LocalTee(pointer),
			I32Eqz,
			If(null),
			I32Const(0),
			LocalSet(result),
			Else,
			I32Const(0),
			LocalSet(index),
			Block(null),
			Loop(null),
			LocalGet(pointer),
			LocalGet(index),
			I32Add,
			I32Load8U(0),
			I32Eqz,
			BrIf(1),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(0),
			End,
			End
		]);
		builder.emitAll(allocStringHeader(module, allocator, [LocalGet(index)], result, [I32Const(0)]));
		builder.emitAll([
			LocalGet(result),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(pointer),
			LocalGet(index),
			MemoryCopy,
			End
		]);
		builder.emitAll(WasmLinearStrings.countUnits(result,
			() -> builder.local("units-" + builder.locals.length, I32)));
		builder.emitAll([LocalGet(result), Return]);
		return module.addFunction(builder.finish());
	}

	static function addStructCopyPointer(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32, I32], results: [I32]},
			[{type: I32}, {type: I32}, {type: I32}], [
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				I32Add,
				I32Load(0),
				LocalSet(4),
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(2),
				I32Add,
				I32Load(0),
				LocalSet(5)
			]
			.concat(allocManagedBytes(module, allocator, [LocalGet(5)], 6))
			.concat([
				LocalGet(6),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(4),
				LocalGet(5),
				MemoryCopy,
				LocalGet(6),
				Return
			])));
}

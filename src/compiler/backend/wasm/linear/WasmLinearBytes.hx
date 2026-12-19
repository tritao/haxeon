package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmLocalRef;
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
			case "__bytes_to_string": addBytesToString(module, name, allocator, bytesDataPointer());
			case "__string_from_bytes": addBytesPrefix(module, name, allocator, bytesDataPointer());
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

	static function addBytesAlloc(module:WasmModule, name:String, allocator:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [{type: I32}],
			[
				LocalGet(0),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				Call(allocator),
				LocalSet(1),
				LocalGet(1),
				I32Const(module.runtimeTypeId(ManagedBytes)),
				I32Store(0),
				LocalGet(1),
				LocalGet(0),
				I32Store(WasmLayout.STRING_LENGTH_OFFSET),
				LocalGet(1),
				LocalGet(0),
				I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
				LocalGet(1),
				Return
			]));
	}

	/** RuntimeData.asciiString: a string of `length` bytes, laid out as `__runtime_set_ascii` then fills it. */
	static function addAsciiString(module:WasmModule, name:String, allocator:Int, failure:WasmLinearFailure):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			length = builder.parameter("length", 0),
			result = builder.local("result", I32);
		builder.localGet(length);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(failure.by(NegativeByteLength), _ -> {});
		builder.localGet(length);
		builder.i32Const(WasmLayout.STRING_BLOCK_OVERHEAD);
		builder.i32Add();
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.localGet(length);
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.localGet(length);
		builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** RuntimeData.setAscii: one byte of a string `__runtime_ascii_string` made; an index outside it traps. */
	static function addSetAscii(module:WasmModule, name:String, failure:WasmLinearFailure):Int {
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
	}

	static function addBytesFromString(module:WasmModule, name:String, allocator:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [{type: I32}],
			[
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				Call(allocator),
				LocalSet(1),
				LocalGet(1),
				I32Const(module.runtimeTypeId(ManagedBytes)),
				I32Store(0),
				LocalGet(1),
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				I32Store(WasmLayout.STRING_LENGTH_OFFSET),
				LocalGet(1),
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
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
			]));
	}

	public static function addBytesLength(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [],
			[
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				Return
			]));

	static function addBytesDataPointer(module:WasmModule):Int {
		var builder = new WasmFunctionBuilder("__haxeon_bytes_data_pointer", {parameters: [I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0),
			data = builder.local("data", I32);
		builder.localGet(bytes);
		builder.emit(I32Eqz);
		builder.emit(If(null));
		builder.i32Const(0);
		builder.return_();
		builder.emit(End);
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.BYTES_VIEW_MARKER_OFFSET));
		builder.i32Const(WasmLayout.BYTES_VIEW_MAGIC);
		builder.emit(I32Eq);
		builder.ifElse(builder -> {
			builder.localGet(bytes);
			builder.emit(I32Load(WasmLayout.BYTES_VIEW_OWNER_OFFSET));
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
			builder.i32Add();
			builder.localGet(bytes);
			builder.emit(I32Load(WasmLayout.BYTES_VIEW_DATA_OFFSET));
			builder.i32Add();
			builder.localSet(data);
		}, builder -> {
			builder.localGet(bytes);
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
			builder.i32Add();
			builder.localSet(data);
		});
		builder.localGet(data);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addBytesData(module:WasmModule, name:String, bytesDataPointer:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0);
		builder.localGet(bytes);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addBytesToString(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0),
			result = builder.local("result", I32);
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.i32Const(WasmLayout.STRING_BLOCK_OVERHEAD);
		builder.i32Add();
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.i32Const(0);
		builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		builder.localGet(result);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(bytes);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.emit(MemoryCopy);
		builder.emitAll(WasmLinearStrings.countUnits(result,
			() -> builder.local("units-" + builder.locals.length, I32)));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** A load at an offset; with a `checkedWidth`, one that reads 0 outside the bytes, or `outsideI32` for an I32 load. */
	static function addBytesLoad(module:WasmModule, name:String, result:WasmValueType, instruction:WasmInstruction,
			bytesDataPointer:Int,
			?after:Array<WasmInstruction>, checkedWidth:Int = 0, outsideI32:Int = 0):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [result]}),
			bytes = builder.parameter("bytes", 0),
			offset = builder.parameter("offset", 1);
		if (checkedWidth > 0) {
			bytesOutsideWidth(builder, bytes, offset, checkedWidth);
			builder.if_(builder -> {
				builder.emit(switch result {
					case F64: F64Const(0);
					case I64: I64Const(0);
					default: I32Const(outsideI32);
				});
				builder.return_();
			});
		}
		builder.localGet(bytes);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(offset);
		builder.i32Add();
		builder.emit(instruction);
		if (after != null)
			builder.emitAll(after);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/**
	 * A store at an offset; with a `checkedWidth`, one that stores nothing outside the bytes and returns whether it stored, for
	 * the caller to throw Haxe's OutsideBounds.
	 */
	static function addBytesStore(module:WasmModule, name:String, valueType:WasmValueType, instruction:WasmInstruction,
			bytesDataPointer:Int,
			?before:Array<WasmInstruction>, checkedWidth:Int = 0):Int {
		var builder = new WasmFunctionBuilder(name, {
			parameters: [I32, I32, valueType],
			results: checkedWidth > 0 ? [I32] : []
		}),
			bytes = builder.parameter("bytes", 0),
			offset = builder.parameter("offset", 1),
			value = builder.parameter("value", 2);
		if (checkedWidth > 0) {
			bytesOutsideWidth(builder, bytes, offset, checkedWidth);
			builder.if_(builder -> {
				builder.i32Const(0);
				builder.return_();
			});
		}
		builder.localGet(bytes);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(offset);
		builder.i32Add();
		builder.localGet(value);
		if (before != null)
			builder.emitAll(before);
		builder.emit(instruction);
		if (checkedWidth > 0)
			builder.i32Const(1);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** Copies a range between two bytes and returns 1, or returns 0 when either range is outside its bytes. */
	static function addBytesBlit(module:WasmModule, name:String, bytesDataPointer:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32, I32, I32], results: [I32]}),
			destination = builder.parameter("destination", 0),
			position = builder.parameter("position", 1),
			source = builder.parameter("source", 2),
			sourcePosition = builder.parameter("sourcePosition", 3),
			length = builder.parameter("length", 4);
		bytesOutsideRange(builder, destination, position, length);
		bytesOutsideRange(builder, source, sourcePosition, length);
		builder.emit(I32Or);
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.return_();
		});
		builder.localGet(destination);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(position);
		builder.i32Add();
		builder.localGet(source);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(sourcePosition);
		builder.i32Add();
		builder.localGet(length);
		builder.emit(MemoryCopy);
		builder.i32Const(1);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** Copies the UTF-8 of a string into `bytes` at `position`. */
	static function addBytesSetUtf8(module:WasmModule, name:String, bytesDataPointer:Int,
			failure:WasmLinearFailure):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: []}),
			bytes = builder.parameter("bytes", 0),
			position = builder.parameter("position", 1),
			text = builder.parameter("text", 2),
			length = builder.local("length", I32);
		builder.localGet(text);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(length);
		bytesRangeCheck(builder, bytes, position, length, failure);
		builder.localGet(bytes);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(position);
		builder.i32Add();
		builder.localGet(text);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(length);
		builder.emit(MemoryCopy);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addBytesSlice(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int,
			failure:WasmLinearFailure):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0),
			offset = builder.parameter("offset", 1),
			length = builder.parameter("length", 2),
			result = builder.local("result", I32);
		bytesRangeCheck(builder, bytes, offset, length, failure);
		builder.localGet(length);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(ManagedBytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.localGet(length);
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.localGet(length);
		builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.localGet(result);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(bytes);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(offset);
		builder.i32Add();
		builder.localGet(length);
		builder.emit(MemoryCopy);
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addBytesView(module:WasmModule, name:String, allocator:Int, failure:WasmLinearFailure):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0),
			offset = builder.parameter("offset", 1),
			length = builder.parameter("length", 2),
			owner = builder.local("owner", I32),
			dataOffset = builder.local("dataOffset", I32),
			roots = builder.local("roots", I32),
			result = builder.local("result", I32);
		bytesRangeCheck(builder, bytes, offset, length, failure);
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.BYTES_VIEW_MARKER_OFFSET));
		builder.i32Const(WasmLayout.BYTES_VIEW_MAGIC);
		builder.emit(I32Eq);
		builder.ifElse(builder -> {
			builder.localGet(bytes);
			builder.emit(I32Load(WasmLayout.BYTES_VIEW_OWNER_OFFSET));
			builder.localSet(owner);
			builder.localGet(bytes);
			builder.emit(I32Load(WasmLayout.BYTES_VIEW_DATA_OFFSET));
			builder.localGet(offset);
			builder.i32Add();
			builder.localSet(dataOffset);
			builder.localGet(bytes);
			builder.emit(I32Load(WasmLayout.BYTES_VIEW_ROOTS_OFFSET));
			builder.localSet(roots);
		}, builder -> {
			builder.localGet(bytes);
			builder.localSet(owner);
			builder.localGet(offset);
			builder.localSet(dataOffset);
		});
		builder.i32Const(WasmLayout.BYTES_VIEW_SIZE);
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(ManagedBytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.i32Const(WasmLayout.BYTES_VIEW_MAGIC);
		builder.emit(I32Store(WasmLayout.BYTES_VIEW_MARKER_OFFSET));
		builder.localGet(result);
		builder.localGet(length);
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.localGet(length);
		builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.localGet(result);
		builder.localGet(owner);
		builder.emit(I32Store(WasmLayout.BYTES_VIEW_OWNER_OFFSET));
		builder.localGet(result);
		builder.localGet(dataOffset);
		builder.emit(I32Store(WasmLayout.BYTES_VIEW_DATA_OFFSET));
		builder.localGet(result);
		builder.localGet(roots);
		builder.emit(I32Store(WasmLayout.BYTES_VIEW_ROOTS_OFFSET));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** Pushes whether `width` bytes at `offset` are outside `bytes`. */
	static function bytesOutsideWidth(builder:WasmFunctionBuilder, bytes:WasmLocalRef, offset:WasmLocalRef,
			width:Int):Void {
		builder.localGet(offset);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.i32Const(width);
		builder.i32Sub();
		builder.localGet(offset);
		builder.emit(I32LtS);
		builder.emit(I32Or);
	}

	/** Pushes whether `length` bytes at `offset` are outside `bytes`. */
	static function bytesOutsideRange(builder:WasmFunctionBuilder, bytes:WasmLocalRef, offset:WasmLocalRef,
			length:WasmLocalRef):Void {
		builder.localGet(offset);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.localGet(length);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.emit(I32Or);
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(offset);
		builder.i32Sub();
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.emit(I32Or);
	}

	static function bytesRangeCheck(builder:WasmFunctionBuilder, bytes:WasmLocalRef, offset:WasmLocalRef,
			length:WasmLocalRef, failure:WasmLinearFailure):Void {
		builder.localGet(offset);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.if_(failure.by(BytesOutOfBounds));
		builder.localGet(length);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.if_(failure.by(BytesOutOfBounds));
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(offset);
		builder.emit(I32LtS);
		builder.if_(failure.by(BytesOutOfBounds));
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(offset);
		builder.i32Sub();
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.if_(failure.by(BytesOutOfBounds));
	}

	static function addBytesPrefix(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0),
			length = builder.parameter("length", 1),
			result = builder.local("result", I32);
		builder.localGet(length);
		builder.i32Const(WasmLayout.STRING_BLOCK_OVERHEAD);
		builder.i32Add();
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.localGet(length);
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.i32Const(0);
		builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		builder.localGet(result);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(bytes);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(length);
		builder.emit(MemoryCopy);
		builder.emitAll(WasmLinearStrings.countUnits(result,
			() -> builder.local("units-" + builder.locals.length, I32)));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addStructCopy(module:WasmModule, name:String, bytesDataPointer:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32, I32], results: []}, [
			{type: I32},
			{type: I32}
		], [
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
	}

	static function addStructSetBorrowedBytes(module:WasmModule, name:String, bytesDataPointer:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: []}, [], [
			LocalGet(0), Call(bytesDataPointer), LocalGet(1), I32Add,
			LocalGet(2), Call(bytesDataPointer), I32Store(0), Return
		]));
	}

	/**
	 * A structure's storage, able to keep the managed values its pointer fields borrow: plain bytes keep their data
	 * inline and have no slot for them, so the storage is a view of `bytes`, with no roots until generated code sets them.
	 */
	static function addStructStorage(module:WasmModule, name:String, allocator:Int):Int {
		var builder = WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [
			{type: I32},
			{type: I32}
		], [
			LocalGet(0),
			I32Load(WasmLayout.STRING_LENGTH_OFFSET),
			LocalSet(1),
			I32Const(WasmLayout.BYTES_VIEW_SIZE),
			Call(allocator),
			LocalSet(2),
			LocalGet(2),
			I32Const(module.runtimeTypeId(ManagedBytes)),
			I32Store(0),
			LocalGet(2),
			I32Const(WasmLayout.BYTES_VIEW_MAGIC),
			I32Store(WasmLayout.BYTES_VIEW_MARKER_OFFSET),
			LocalGet(2),
			LocalGet(1),
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(2),
			LocalGet(1),
			I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
			LocalGet(2),
			LocalGet(0),
			I32Store(WasmLayout.BYTES_VIEW_OWNER_OFFSET),
			LocalGet(2),
			I32Const(0),
			I32Store(WasmLayout.BYTES_VIEW_DATA_OFFSET),
			LocalGet(2),
			I32Const(0),
			I32Store(WasmLayout.BYTES_VIEW_ROOTS_OFFSET),
			LocalGet(2),
			Return
		]);
		return module.addFunction(builder);
	}

	/** The roots of a structure's storage, or 0 for one without them, or for bytes that are not a view. */
	static function addStructGetRoots(module:WasmModule, name:String):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [],
			[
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
	}

	/** Sets a structure's roots; its storage is a view (`addStructStorage`, or a slice of one). */
	static function addStructSetRoots(module:WasmModule, name:String, failure:WasmLinearFailure):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: []}, [],
			[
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
	}

	static function addStructUtf8Copy(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int {
		var builder = WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [
			{type: I32},
			{type: I32},
			{type: I32}
		], [
			LocalGet(0),
			I32Load(WasmLayout.STRING_LENGTH_OFFSET),
			LocalSet(1),
			LocalGet(1),
			I32Const(1),
			I32Add,
			LocalSet(2),
			LocalGet(2),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			Call(allocator),
			LocalSet(3),
			LocalGet(3),
			I32Const(module.runtimeTypeId(ManagedBytes)),
			I32Store(0),
			LocalGet(3),
			LocalGet(2),
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(3),
			LocalGet(2),
			I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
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
		]);
		return module.addFunction(builder);
	}

	static function addStructGetPointer(module:WasmModule, name:String, bytesDataPointer:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: [I32]}, [],
			[
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				I32Add,
				I32Load(0),
				Return
			]));
	}

	/** Copies `size` bytes at a linear address into new Bytes, for HXI callback entries receiving records. */
	static function addStructFromLinear(module:WasmModule, name:String, allocator:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]},
			[{type: I32}], [
				LocalGet(1),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				Call(allocator),
				LocalSet(2),
				LocalGet(2),
				I32Const(module.runtimeTypeId(ManagedBytes)),
				I32Store(0),
				LocalGet(2),
				LocalGet(1),
				I32Store(WasmLayout.STRING_LENGTH_OFFSET),
				LocalGet(2),
				LocalGet(1),
				I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
				LocalGet(2),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(0),
				LocalGet(1),
				MemoryCopy,
				LocalGet(2),
				Return
			]));
	}

	/** Copies the first `size` bytes of a record to a linear address, for HXI callback entries returning records. */
	static function addStructToLinear(module:WasmModule, name:String, bytesDataPointer:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32], results: []}, [], [
			LocalGet(1),
			LocalGet(0),
			Call(bytesDataPointer),
			LocalGet(2),
			MemoryCopy,
			Return
		]));
	}

	static function addStructSetPointer(module:WasmModule, name:String, bytesDataPointer:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32, I32], results: []}, [],
			[
				LocalGet(0),
				Call(bytesDataPointer),
				LocalGet(1),
				I32Add,
				LocalGet(2),
				I32Store(0),
				Return
			]));
	}

	static function addStructSetUtf8(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int,
			failure:WasmLinearFailure):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32, I32], results: []}),
			bytes = builder.parameter("bytes", 0),
			offset = builder.parameter("offset", 1),
			input = builder.parameter("input", 2),
			nullable = builder.parameter("nullable", 3),
			roots = builder.local("roots", I32),
			rootIndex = builder.local("rootIndex", I32),
			length = builder.local("length", I32),
			copy = builder.local("copy", I32);
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.BYTES_VIEW_ROOTS_OFFSET));
		builder.localSet(roots);
		builder.localGet(offset);
		builder.i32Const(2);
		builder.emit(I32ShrU);
		builder.i32Const(1);
		builder.i32Add();
		builder.localSet(rootIndex);
		builder.localGet(rootIndex);
		builder.localGet(roots);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.emit(I32LtS);
		builder.i32Eqz();
		builder.if_(failure.by(InvalidRootStorage));
		builder.localGet(input);
		builder.i32Eqz();
		builder.ifElse(builder -> {
			builder.localGet(nullable);
			builder.i32Eqz();
			builder.if_(failure.by(NullAccess));
			builder.localGet(roots);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localGet(rootIndex);
			builder.i32Const(4);
			builder.emit(I32Mul);
			builder.i32Add();
			builder.i32Const(0);
			builder.emit(I32Store(0));
			builder.localGet(bytes);
			builder.call(builder.functionRef(bytesDataPointer));
			builder.localGet(offset);
			builder.i32Add();
			builder.i32Const(0);
			builder.emit(I32Store(0));
		}, builder -> {
			builder.localGet(input);
			builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
			builder.localSet(length);
			builder.localGet(length);
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET + 1);
			builder.i32Add();
			builder.call(builder.functionRef(allocator));
			builder.localSet(copy);
			builder.localGet(copy);
			builder.i32Const(module.runtimeTypeId(ManagedBytes));
			builder.emit(I32Store(0));
			builder.localGet(copy);
			builder.localGet(length);
			builder.i32Const(1);
			builder.i32Add();
			builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
			builder.localGet(copy);
			builder.localGet(length);
			builder.i32Const(1);
			builder.i32Add();
			builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
			builder.localGet(copy);
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
			builder.i32Add();
			builder.localGet(input);
			builder.call(builder.functionRef(bytesDataPointer));
			builder.localGet(length);
			builder.emit(MemoryCopy);
			builder.localGet(copy);
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
			builder.i32Add();
			builder.localGet(length);
			builder.i32Add();
			builder.i32Const(0);
			builder.emit(I32Store8(0));
			builder.localGet(roots);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localGet(rootIndex);
			builder.i32Const(4);
			builder.emit(I32Mul);
			builder.i32Add();
			builder.localGet(copy);
			builder.emit(I32Store(0));
			builder.localGet(bytes);
			builder.call(builder.functionRef(bytesDataPointer));
			builder.localGet(offset);
			builder.i32Add();
			builder.localGet(copy);
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
			builder.i32Add();
			builder.emit(I32Store(0));
		});
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addStructGetUtf8(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			value = builder.parameter("value", 0),
			offset = builder.parameter("offset", 1),
			result = builder.parameter("result", 2),
			pointer = builder.local("pointer", I32),
			index = builder.local("index", I32),
			_unused = builder.local("unused", I32);
		builder.localGet(value);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(offset);
		builder.i32Add();
		builder.emit(I32Load(0));
		builder.localSet(pointer);
		builder.localGet(pointer);
		builder.i32Eqz();
		builder.ifElse(builder -> {
			builder.i32Const(0);
			builder.localSet(result);
		}, builder -> {
			builder.i32Const(0);
			builder.localSet(index);
			builder.block(builder -> {
				builder.loop(builder -> {
					builder.localGet(pointer);
					builder.localGet(index);
					builder.i32Add();
					builder.emit(I32Load8U(0));
					builder.i32Eqz();
					builder.emit(BrIf(1));
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(index);
					builder.emit(Br(0));
				});
			});
			builder.localGet(index);
			builder.i32Const(WasmLayout.STRING_BLOCK_OVERHEAD);
			builder.i32Add();
			builder.call(builder.functionRef(allocator));
			builder.localSet(result);
			builder.localGet(result);
			builder.i32Const(module.runtimeTypeId(Bytes));
			builder.emit(I32Store(0));
			builder.localGet(result);
			builder.localGet(index);
			builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
			builder.localGet(result);
			builder.i32Const(0);
			builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
			builder.localGet(result);
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
			builder.i32Add();
			builder.localGet(pointer);
			builder.localGet(index);
			builder.emit(MemoryCopy);
		});
		builder.emitAll(WasmLinearStrings.countUnits(result,
			() -> builder.local("units-" + builder.locals.length, I32)));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addStructCopyPointer(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32, I32, I32], results: [I32]},
			[
				{type: I32},
				{type: I32},
				{type: I32}
			], [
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
				LocalSet(5),
				LocalGet(5),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				Call(allocator),
				LocalSet(6),
				LocalGet(6),
				I32Const(module.runtimeTypeId(ManagedBytes)),
				I32Store(0),
				LocalGet(6),
				LocalGet(5),
				I32Store(WasmLayout.STRING_LENGTH_OFFSET),
				LocalGet(6),
				LocalGet(5),
				I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
				LocalGet(6),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(4),
				LocalGet(5),
				MemoryCopy,
				LocalGet(6),
				Return
			]));
	}
}

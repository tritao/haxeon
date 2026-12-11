package compiler.backend.wasm.linear;

import compiler.ir.model.IrArrayNatives;
import compiler.ir.model.Ir.IrType;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmLocalRef;

class WasmLinearArrays {
	/** The Wasm value an element of storage type `element` is held in. */
	public static function elementValue(element:IrType):WasmValueType
		return switch element {
			case F64: F64;
			case F32: F32;
			case I64 | U64: I64;
			default: I32;
		};

	/** Reads an element of storage type `element`, extended to its value as its type says. */
	public static function arrayLoad(element:IrType, offset:Int):WasmInstruction
		return switch element {
			case I8: I32Load8S(offset);
			case U8: I32Load8U(offset);
			case I16: I32Load16S(offset);
			case U16: I32Load16U(offset);
			case F64: F64Load(offset);
			case F32: F32Load(offset);
			case I64 | U64: I64Load(offset);
			default: I32Load(offset);
		};

	public static function arrayStore(element:IrType, offset:Int):WasmInstruction
		return switch element {
			case I8 | U8: I32Store8(offset);
			case I16 | U16: I32Store16(offset);
			case F64: F64Store(offset);
			case F32: F32Store(offset);
			case I64 | U64: I64Store(offset);
			default: I32Store(offset);
		};

	static function arrayEqual(element:IrType):WasmInstruction
		return switch elementValue(element) {
			case F64: F64Eq;
			case F32: F32Eq;
			case I64: I64Eq;
			default: I32Eq;
		};

	public static function arrayZero(element:IrType):WasmInstruction
		return switch elementValue(element) {
			case F64: F64Const(0.0);
			case F32: F32Const(0.0);
			case I64: I64Const(0);
			default: I32Const(0);
		};

	public static function addArrayCopy(module:WasmModule, name:String, element:IrType, allocator:Int):Int {
		var stride = WasmLayout.arrayStride(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			source = builder.parameter("source", 0),
			sourceLength = builder.local("sourceLength", I32),
			copy = builder.local("copy", I32),
			data = builder.local("data", I32),
			capacity = builder.local("capacity", I32);
		builder.localGet(source);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(sourceLength);
		builder.i32Const(WasmLayout.ARRAY_HEADER_SIZE);
		builder.call(builder.functionRef(allocator));
		builder.localSet(copy);
		builder.localGet(copy);
		builder.i32Const(module.runtimeTypeId(Array(Dyn)));
		builder.emit(I32Store(0));
		copyElementType(builder, copy, source);
		builder.localGet(copy);
		builder.localGet(sourceLength);
		builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localGet(copy);
		builder.localGet(sourceLength);
		builder.i32Const(8);
		builder.i32Add();
		builder.localTee(capacity);
		builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.localGet(capacity);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.call(builder.functionRef(allocator));
		builder.localSet(data);
		builder.localGet(data);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.i32Const(WasmLayout.GC_BLOCK_LINK_OFFSET);
		builder.i32Add();
		builder.localGet(copy);
		builder.emit(I32Store(0));
		builder.localGet(copy);
		builder.localGet(data);
		builder.emit(I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(data);
		builder.localGet(source);
		builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(sourceLength);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.emit(MemoryCopy);
		builder.localGet(copy);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArrayJoinBytes(module:WasmModule, name:String, allocator:Int, stringConcat:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			values = builder.parameter("values", 0),
			separator = builder.parameter("separator", 1),
			result = builder.local("result", I32),
			index = builder.local("index", I32);
		builder.local("unused_4", I32);
		builder.local("unused_5", I32);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.i32Const(0);
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.i32Const(0);
		builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		builder.i32Const(0);
		builder.localSet(index);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(values);
				builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(index);
					builder.i32Eqz();
					builder.ifElse(_ -> {}, builder -> {
						builder.localGet(result);
						builder.localGet(separator);
						builder.call(builder.functionRef(stringConcat));
						builder.localSet(result);
					});
					builder.localGet(result);
					builder.localGet(values);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(index);
					builder.i32Const(4);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(I32Load(0));
					builder.call(builder.functionRef(stringConcat));
					builder.localSet(result);
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(index);
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(0)));
			});
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArrayIndexOf(module:WasmModule, name:String, element:IrType,
			stringEqual:Null<Int>):Int {
		var stride = WasmLayout.arrayStride(element), elementType = elementValue(element);
		var compare = stringEqual == null ? arrayEqual(element) : null;
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, elementType], results: [I32]}),
			array = builder.parameter("array", 0),
			searched = builder.parameter("searched", 1),
			index = builder.local("index", I32),
			foundIndex = builder.local("foundIndex", I32);
		builder.i32Const(0);
		builder.localSet(index);
		builder.i32Const(-1);
		builder.localSet(foundIndex);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(array);
				builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(index);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(arrayLoad(element, 0));
					builder.localGet(searched);
					builder.emit(stringEqual == null ? compare : Call(stringEqual));
					builder.if_(builder -> {
						builder.localGet(index);
						builder.localSet(foundIndex);
						builder.emit(Br(3));
					});
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(index);
					builder.emit(Br(1));
				}, _ -> {});
			});
		});
		builder.localGet(foundIndex);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArraySlice(module:WasmModule, name:String, element:IrType, allocator:Int):Int {
		var stride = WasmLayout.arrayStride(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			source = builder.parameter("source", 0),
			startIndex = builder.parameter("startIndex", 1),
			endIndex = builder.parameter("endIndex", 2),
			sourceLength = builder.local("sourceLength", I32),
			start = builder.local("start", I32),
			end = builder.local("end", I32),
			length = builder.local("length", I32),
			result = builder.local("result", I32),
			data = builder.local("data", I32);
		builder.localGet(source);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(sourceLength);
		builder.localGet(startIndex);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.localGet(sourceLength);
			builder.localGet(startIndex);
			builder.i32Add();
			builder.localSet(start);
		}, builder -> {
			builder.localGet(startIndex);
			builder.localSet(start);
		});
		builder.localGet(start);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.localSet(start);
		});
		builder.localGet(start);
		builder.localGet(sourceLength);
		builder.emit(I32LtS);
		builder.ifElse(_ -> {}, builder -> {
			builder.localGet(sourceLength);
			builder.localSet(start);
		});
		builder.localGet(endIndex);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.localGet(sourceLength);
			builder.localGet(endIndex);
			builder.i32Add();
			builder.localSet(end);
		}, builder -> {
			builder.localGet(endIndex);
			builder.localSet(end);
		});
		builder.localGet(end);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.localSet(end);
		});
		builder.localGet(end);
		builder.localGet(sourceLength);
		builder.emit(I32LtS);
		builder.ifElse(_ -> {}, builder -> {
			builder.localGet(sourceLength);
			builder.localSet(end);
		});
		builder.localGet(end);
		builder.localGet(start);
		builder.emit(I32LtS);
		builder.if_(builder -> {
			builder.localGet(start);
			builder.localSet(end);
		});
		builder.localGet(end);
		builder.localGet(start);
		builder.i32Sub();
		builder.localSet(length);
		builder.i32Const(WasmLayout.ARRAY_HEADER_SIZE);
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Array(Dyn)));
		builder.emit(I32Store(0));
		copyElementType(builder, result, source);
		builder.localGet(result);
		builder.localGet(length);
		builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localGet(result);
		builder.localGet(length);
		builder.i32Const(8);
		builder.i32Add();
		builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.localGet(length);
		builder.i32Const(8);
		builder.i32Add();
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.call(builder.functionRef(allocator));
		builder.localSet(data);
		builder.localGet(data);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.i32Const(WasmLayout.GC_BLOCK_LINK_OFFSET);
		builder.i32Add();
		builder.localGet(result);
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.localGet(data);
		builder.emit(I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(data);
		builder.localGet(source);
		builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(start);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.i32Add();
		builder.localGet(length);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.emit(MemoryCopy);
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArrayConcat(module:WasmModule, name:String, element:IrType, allocator:Int):Int {
		var stride = WasmLayout.arrayStride(element);
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]},
			[for (_ in 0...4) {
				type: I32
			}], [
				LocalGet(0),
				I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
				LocalSet(2),
				LocalGet(1),
				I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
				LocalSet(3),
				I32Const(WasmLayout.ARRAY_HEADER_SIZE),
				Call(allocator),
				LocalSet(4),
				LocalGet(4),
				LocalGet(2),
				LocalGet(3),
				I32Add,
				I32Store(WasmLayout.ARRAY_LENGTH_OFFSET),
				LocalGet(4),
				LocalGet(2),
				LocalGet(3),
				I32Add,
				I32Const(8),
				I32Add,
				I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
				LocalGet(4),
				I32Const(module.runtimeTypeId(Array(Dyn))),
				I32Store(0),
				LocalGet(4),
				LocalGet(0),
				I32Load(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET),
				I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET),
				LocalGet(2),
				LocalGet(3),
				I32Add,
				I32Const(8),
				I32Add,
				I32Const(stride),
				I32Mul,
				Call(allocator),
				LocalSet(5),
				LocalGet(5),
				I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
				I32Sub,
				I32Const(WasmLayout.GC_BLOCK_LINK_OFFSET),
				I32Add,
				LocalGet(4),
				I32Store(0),
				LocalGet(4),
				LocalGet(5),
				I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
				LocalGet(5),
				LocalGet(0),
				I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
				LocalGet(2),
				I32Const(stride),
				I32Mul,
				MemoryCopy,
				LocalGet(5),
				LocalGet(2),
				I32Const(stride),
				I32Mul,
				I32Add,
				LocalGet(1),
				I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
				LocalGet(3),
				I32Const(stride),
				I32Mul,
				MemoryCopy,
				LocalGet(4),
				Return
			]));
	}

	public static function addArrayPush(module:WasmModule, name:String, element:IrType,
			allocator:Int):Int {
		var stride = WasmLayout.arrayStride(element), elementType = elementValue(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, elementType], results: [I32]}),
			array = builder.parameter("array", 0),
			value = builder.parameter("value", 1),
			length = builder.local("length", I32),
			capacity = builder.local("capacity", I32),
			data = builder.local("data", I32),
			newLength = builder.local("newLength", I32);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.localGet(length);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.emit(I32LtS);
		builder.ifElse(_ -> {}, builder -> {
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET));
			builder.localTee(capacity);
			builder.i32Eqz();
			builder.ifElse(builder -> {
				builder.i32Const(8);
				builder.localSet(capacity);
			}, builder -> {
				builder.localGet(capacity);
				builder.i32Const(2);
				builder.emit(I32Mul);
				builder.localSet(capacity);
			});
			builder.localGet(capacity);
			builder.i32Const(stride);
			builder.emit(I32Mul);
			builder.call(builder.functionRef(allocator));
			builder.localSet(data);
			builder.localGet(data);
			builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
			builder.i32Sub();
			builder.i32Const(WasmLayout.GC_BLOCK_LINK_OFFSET);
			builder.i32Add();
			builder.localGet(array);
			builder.emit(I32Store(0));
			builder.localGet(data);
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localGet(length);
			builder.i32Const(stride);
			builder.emit(I32Mul);
			builder.emit(MemoryCopy);
			builder.localGet(array);
			builder.localGet(data);
			builder.emit(I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localGet(array);
			builder.localGet(capacity);
			builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		});
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(length);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.i32Add();
		builder.localGet(value);
		builder.emit(arrayStore(element, 0));
		builder.localGet(array);
		builder.localGet(length);
		builder.i32Const(1);
		builder.i32Add();
		builder.localTee(newLength);
		builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localGet(newLength);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArrayPop(module:WasmModule, name:String, element:IrType, failure:WasmLinearFailure):Int {
		var stride = WasmLayout.arrayStride(element), elementType = elementValue(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [elementType]}),
			array = builder.parameter("array", 0),
			length = builder.local("length", I32),
			index = builder.local("index", I32),
			value = builder.local("value", elementType);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.i32Const(0);
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.localGet(length);
			builder.i32Const(1);
			builder.i32Sub();
			builder.localSet(index);
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localGet(index);
			builder.i32Const(stride);
			builder.emit(I32Mul);
			builder.i32Add();
			builder.emit(arrayLoad(element, 0));
			builder.localSet(value);
			builder.localGet(array);
			builder.localGet(index);
			builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		}, failure.by(EmptyPop));
		builder.localGet(value);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArrayUnshift(module:WasmModule, name:String, element:IrType,
			allocator:Int):Int {
		var stride = WasmLayout.arrayStride(element), elementType = elementValue(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, elementType], results: [I32]}),
			array = builder.parameter("array", 0),
			value = builder.parameter("value", 1),
			length = builder.local("length", I32),
			index = builder.local("index", I32),
			capacity = builder.local("capacity", I32),
			data = builder.local("data", I32);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.localGet(length);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.emit(I32LtS);
		builder.ifElse(_ -> {}, builder -> {
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET));
			builder.localTee(capacity);
			builder.i32Eqz();
			builder.ifElse(builder -> {
				builder.i32Const(8);
				builder.localSet(capacity);
			}, builder -> {
				builder.localGet(capacity);
				builder.i32Const(2);
				builder.emit(I32Mul);
				builder.localSet(capacity);
			});
			builder.localGet(capacity);
			builder.i32Const(stride);
			builder.emit(I32Mul);
			builder.call(builder.functionRef(allocator));
			builder.localSet(data);
			builder.localGet(data);
			builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
			builder.i32Sub();
			builder.i32Const(WasmLayout.GC_BLOCK_LINK_OFFSET);
			builder.i32Add();
			builder.localGet(array);
			builder.emit(I32Store(0));
			builder.localGet(data);
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localGet(length);
			builder.i32Const(stride);
			builder.emit(I32Mul);
			builder.emit(MemoryCopy);
			builder.localGet(array);
			builder.localGet(data);
			builder.emit(I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localGet(array);
			builder.localGet(capacity);
			builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		});
		builder.localGet(length);
		builder.localSet(index);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.i32Const(0);
				builder.localGet(index);
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Sub();
					builder.localSet(index);
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Add();
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(index);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(arrayLoad(element, 0));
					builder.emit(arrayStore(element, 0));
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(2)));
			});
		});
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(value);
		builder.emit(arrayStore(element, 0));
		builder.localGet(array);
		builder.localGet(length);
		builder.i32Const(1);
		builder.i32Add();
		builder.localTee(index);
		builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localGet(index);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArrayInsert(module:WasmModule, name:String, element:IrType,
			allocator:Int):Int {
		var stride = WasmLayout.arrayStride(element), elementType = elementValue(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, elementType], results: []}),
			array = builder.parameter("array", 0),
			requestedIndex = builder.parameter("requestedIndex", 1),
			value = builder.parameter("value", 2),
			length = builder.local("length", I32),
			index = builder.local("index", I32),
			cursor = builder.local("cursor", I32),
			capacity = builder.local("capacity", I32),
			data = builder.local("data", I32);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.localGet(requestedIndex);
		builder.localSet(index);
		builder.localGet(index);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.localGet(index);
			builder.localGet(length);
			builder.i32Add();
			builder.localSet(index);
		}, _ -> {});
		builder.localGet(index);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.i32Const(0);
			builder.localSet(index);
		}, _ -> {});
		builder.localGet(index);
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.ifElse(_ -> {}, builder -> {
			builder.localGet(length);
			builder.localSet(index);
		});
		builder.localGet(length);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.emit(I32LtS);
		builder.ifElse(_ -> {}, builder -> {
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET));
			builder.localTee(capacity);
			builder.i32Eqz();
			builder.ifElse(builder -> {
				builder.i32Const(8);
				builder.localSet(capacity);
			}, builder -> {
				builder.localGet(capacity);
				builder.i32Const(2);
				builder.emit(I32Mul);
				builder.localSet(capacity);
			});
			builder.localGet(capacity);
			builder.i32Const(stride);
			builder.emit(I32Mul);
			builder.call(builder.functionRef(allocator));
			builder.localSet(data);
			builder.localGet(data);
			builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
			builder.i32Sub();
			builder.i32Const(WasmLayout.GC_BLOCK_LINK_OFFSET);
			builder.i32Add();
			builder.localGet(array);
			builder.emit(I32Store(0));
			builder.localGet(data);
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localGet(length);
			builder.i32Const(stride);
			builder.emit(I32Mul);
			builder.emit(MemoryCopy);
			builder.localGet(array);
			builder.localGet(data);
			builder.emit(I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localGet(array);
			builder.localGet(capacity);
			builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		});
		builder.localGet(length);
		builder.localSet(cursor);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(cursor);
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(cursor);
					builder.i32Const(1);
					builder.i32Sub();
					builder.localSet(cursor);
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(cursor);
					builder.i32Const(1);
					builder.i32Add();
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(cursor);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(arrayLoad(element, 0));
					builder.emit(arrayStore(element, 0));
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(2)));
			});
		});
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(index);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.i32Add();
		builder.localGet(value);
		builder.emit(arrayStore(element, 0));
		builder.localGet(array);
		builder.localGet(length);
		builder.i32Const(1);
		builder.i32Add();
		builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		return module.addFunction(builder.finish());
	}

	public static function addArrayShift(module:WasmModule, name:String, element:IrType,
			failure:WasmLinearFailure):Int {
		var stride = WasmLayout.arrayStride(element), elementType = elementValue(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [elementType]}),
			array = builder.parameter("array", 0),
			length = builder.local("length", I32),
			value = builder.local("value", elementType),
			index = builder.local("index", I32);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.i32Const(0);
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.emit(arrayLoad(element, 0));
			builder.localSet(value);
			builder.i32Const(1);
			builder.localSet(index);
			builder.block(builder -> {
				builder.loop(builder -> {
					builder.localGet(index);
					builder.localGet(length);
					builder.emit(I32LtS);
					builder.ifElse(builder -> {
						builder.localGet(array);
						builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
						builder.localGet(index);
						builder.i32Const(1);
						builder.i32Sub();
						builder.i32Const(stride);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.localGet(array);
						builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
						builder.localGet(index);
						builder.i32Const(stride);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.emit(arrayLoad(element, 0));
						builder.emit(arrayStore(element, 0));
						builder.localGet(index);
						builder.i32Const(1);
						builder.i32Add();
						builder.localSet(index);
						builder.emit(Br(1));
					}, builder -> builder.emit(Br(2)));
				});
			});
			builder.localGet(array);
			builder.localGet(length);
			builder.i32Const(1);
			builder.i32Sub();
			builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		}, failure.by(EmptyShift));
		builder.localGet(value);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArrayResize(module:WasmModule, name:String, element:IrType,
			allocator:Int, failure:WasmLinearFailure):Int {
		var stride = WasmLayout.arrayStride(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: []}),
			array = builder.parameter("array", 0),
			newLength = builder.parameter("newLength", 1),
			length = builder.local("length", I32),
			cursor = builder.local("cursor", I32),
			clearEnd = builder.local("clearEnd", I32),
			newCapacity = builder.local("newCapacity", I32),
			newData = builder.local("newData", I32);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.localGet(newLength);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			failure.emit(builder, NegativeResize);
		}, builder -> {
			builder.localGet(newLength);
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET));
			builder.emit(I32LeS);
			builder.ifElse(builder -> {}, builder -> {
				builder.localGet(array);
				builder.emit(I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET));
				builder.i32Const(2);
				builder.emit(I32Mul);
				builder.localSet(newCapacity);
				builder.localGet(newCapacity);
				builder.localGet(newLength);
				builder.emit(I32LtS);
				builder.if_(builder -> {
					builder.localGet(newLength);
					builder.localSet(newCapacity);
				});
				builder.localGet(newCapacity);
				builder.i32Const(stride);
				builder.emit(I32Mul);
				builder.call(builder.functionRef(allocator));
				builder.localSet(newData);
				builder.localGet(newData);
				builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
				builder.i32Sub();
				builder.i32Const(WasmLayout.GC_BLOCK_LINK_OFFSET);
				builder.i32Add();
				builder.localGet(array);
				builder.emit(I32Store(0));
				builder.localGet(newData);
				builder.localGet(array);
				builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
				builder.localGet(length);
				builder.i32Const(stride);
				builder.emit(I32Mul);
				builder.emit(MemoryCopy);
				builder.localGet(array);
				builder.localGet(newData);
				builder.emit(I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
				builder.localGet(array);
				builder.localGet(newCapacity);
				builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
			});
			// Clear both the newly exposed elements and the discarded tail. This
			// also releases managed references when a live array is shrunk.
			builder.localGet(length);
			builder.localGet(newLength);
			builder.emit(I32LtS);
			builder.ifElse(builder -> {
				builder.localGet(length);
				builder.localSet(cursor);
				builder.localGet(newLength);
				builder.localSet(clearEnd);
			}, builder -> {
				builder.localGet(newLength);
				builder.localSet(cursor);
				builder.localGet(length);
				builder.localSet(clearEnd);
			});
			builder.block(builder -> {
				builder.loop(builder -> {
					builder.localGet(cursor);
					builder.localGet(clearEnd);
					builder.emit(I32LtS);
					builder.ifElse(builder -> {
						builder.localGet(array);
						builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
						builder.localGet(cursor);
						builder.i32Const(stride);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.emit(arrayZero(element));
						builder.emit(arrayStore(element, 0));
						builder.localGet(cursor);
						builder.i32Const(1);
						builder.i32Add();
						builder.localSet(cursor);
						builder.emit(Br(1));
					}, builder -> builder.emit(Br(2)));
				});
			});
			builder.localGet(array);
			builder.localGet(newLength);
			builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		});
		return module.addFunction(builder.finish());
	}

	public static function addArrayRemove(module:WasmModule, name:String, element:IrType,
			stringEqual:Null<Int>):Int {
		var stride = WasmLayout.arrayStride(element), elementType = elementValue(element);
		var compare = stringEqual == null ? arrayEqual(element) : null,
			builder = new WasmFunctionBuilder(name, {parameters: [I32, elementType], results: [I32]}),
			array = builder.parameter("array", 0),
			searched = builder.parameter("searched", 1),
			length = builder.local("length", I32),
			index = builder.local("index", I32),
			foundIndex = builder.local("foundIndex", I32);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.i32Const(0);
		builder.localSet(index);
		builder.i32Const(-1);
		builder.localSet(foundIndex);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(length);
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(index);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(arrayLoad(element, 0));
					builder.localGet(searched);
					builder.emit(stringEqual == null ? compare : Call(stringEqual));
					builder.if_(builder -> {
						builder.localGet(index);
						builder.localSet(foundIndex);
						builder.emit(Br(3));
					});
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(index);
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(2)));
			});
		});
		builder.i32Const(-1);
		builder.localGet(foundIndex);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.localGet(foundIndex);
			builder.i32Const(1);
			builder.i32Add();
			builder.localSet(index);
			builder.block(builder -> {
				builder.loop(builder -> {
					builder.localGet(index);
					builder.localGet(length);
					builder.emit(I32LtS);
					builder.ifElse(builder -> {
						builder.localGet(array);
						builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
						builder.localGet(index);
						builder.i32Const(1);
						builder.i32Sub();
						builder.i32Const(stride);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.localGet(array);
						builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
						builder.localGet(index);
						builder.i32Const(stride);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.emit(arrayLoad(element, 0));
						builder.emit(arrayStore(element, 0));
						builder.localGet(index);
						builder.i32Const(1);
						builder.i32Add();
						builder.localSet(index);
						builder.emit(Br(1));
					}, builder -> builder.emit(Br(2)));
				});
			});
			builder.localGet(array);
			builder.localGet(length);
			builder.i32Const(1);
			builder.i32Sub();
			builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
			builder.i32Const(1);
			builder.localSet(foundIndex);
		}, builder -> {
			builder.i32Const(0);
			builder.localSet(foundIndex);
		});
		builder.localGet(foundIndex);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArrayReverse(module:WasmModule, name:String, element:IrType):Int {
		var stride = WasmLayout.arrayStride(element), elementType = elementValue(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: []}),
			array = builder.parameter("array", 0),
			length = builder.local("length", I32),
			left = builder.local("left", I32),
			right = builder.local("right", I32),
			temporary = builder.local("temporary", elementType);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.i32Const(0);
		builder.localSet(left);
		builder.localGet(length);
		builder.i32Const(1);
		builder.i32Sub();
		builder.localSet(right);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(left);
				builder.localGet(right);
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(left);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(arrayLoad(element, 0));
					builder.localSet(temporary);
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(left);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(right);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(arrayLoad(element, 0));
					builder.emit(arrayStore(element, 0));
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(right);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.localGet(temporary);
					builder.emit(arrayStore(element, 0));
					builder.localGet(left);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(left);
					builder.localGet(right);
					builder.i32Const(1);
					builder.i32Sub();
					builder.localSet(right);
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(2)));
			});
		});
		return module.addFunction(builder.finish());
	}

	public static function addArraySplice(module:WasmModule, name:String, element:IrType, allocator:Int):Int {
		var stride = WasmLayout.arrayStride(element);
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			array = builder.parameter("array", 0),
			requestedStart = builder.parameter("requestedStart", 1),
			requestedDeleteCount = builder.parameter("requestedDeleteCount", 2),
			length = builder.local("length", I32),
			start = builder.local("start", I32),
			deleteCount = builder.local("deleteCount", I32),
			removed = builder.local("removed", I32),
			tailLength = builder.local("tailLength", I32),
			removedData = builder.local("removedData", I32);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.localGet(requestedStart);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.localGet(length);
			builder.localGet(requestedStart);
			builder.i32Add();
			builder.localSet(start);
		}, builder -> {
			builder.localGet(requestedStart);
			builder.localSet(start);
		});
		builder.localGet(start);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.localSet(start);
		});
		builder.localGet(start);
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.ifElse(_ -> {}, builder -> {
			builder.localGet(length);
			builder.localSet(start);
		});
		builder.localGet(requestedDeleteCount);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.i32Const(0);
			builder.localSet(deleteCount);
		}, builder -> {
			builder.localGet(requestedDeleteCount);
			builder.localSet(deleteCount);
		});
		builder.localGet(deleteCount);
		builder.localGet(length);
		builder.localGet(start);
		builder.i32Sub();
		builder.emit(I32LtS);
		builder.ifElse(_ -> {}, builder -> {
			builder.localGet(length);
			builder.localGet(start);
			builder.i32Sub();
			builder.localSet(deleteCount);
		});
		builder.i32Const(WasmLayout.ARRAY_HEADER_SIZE);
		builder.call(builder.functionRef(allocator));
		builder.localSet(removed);
		builder.localGet(removed);
		builder.i32Const(module.runtimeTypeId(Array(Dyn)));
		builder.emit(I32Store(0));
		copyElementType(builder, removed, array);
		builder.localGet(removed);
		builder.localGet(deleteCount);
		builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localGet(removed);
		builder.localGet(deleteCount);
		builder.i32Const(8);
		builder.i32Add();
		builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.localGet(deleteCount);
		builder.i32Const(8);
		builder.i32Add();
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.call(builder.functionRef(allocator));
		builder.localSet(removedData);
		builder.localGet(removedData);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.i32Const(WasmLayout.GC_BLOCK_LINK_OFFSET);
		builder.i32Add();
		builder.localGet(removed);
		builder.emit(I32Store(0));
		builder.localGet(removed);
		builder.localGet(removedData);
		builder.emit(I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(removedData);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(start);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.i32Add();
		builder.localGet(deleteCount);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.emit(MemoryCopy);
		builder.localGet(length);
		builder.localGet(start);
		builder.i32Sub();
		builder.localGet(deleteCount);
		builder.i32Sub();
		builder.localSet(tailLength);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(start);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.i32Add();
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(start);
		builder.localGet(deleteCount);
		builder.i32Add();
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.i32Add();
		builder.localGet(tailLength);
		builder.i32Const(stride);
		builder.emit(I32Mul);
		builder.emit(MemoryCopy);
		builder.localGet(array);
		builder.localGet(length);
		builder.localGet(deleteCount);
		builder.i32Sub();
		builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localGet(removed);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addArrayAllocator(module:WasmModule, name:String, element:IrType, allocator:Int):Int {
		var stride = WasmLayout.arrayStride(element);
		var type:WasmFunctionType = {parameters: [I32], results: [I32]};
		var body:Array<WasmInstruction> = [
			I32Const(WasmLayout.ARRAY_HEADER_SIZE),
			Call(allocator),
			LocalSet(1),
			LocalGet(1),
			I32Const(module.runtimeTypeId(Array(Dyn))),
			I32Store(0),
			LocalGet(1),
			I32Const(module.runtimeTypeId(storageElementType(element))),
			I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET),
			LocalGet(1),
			LocalGet(0),
			I32Store(WasmLayout.ARRAY_LENGTH_OFFSET),
			LocalGet(1),
			LocalGet(0),
			I32Const(8),
			I32Add,
			LocalTee(2),
			I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
			LocalGet(2),
			I32Const(stride),
			I32Mul,
			Call(allocator),
			LocalSet(3)
		];
		// Scalar storage holds no references: the collector need not scan it. Strings and every other reference are scanned.
		if (holdsNoReferences(element))
			body = body.concat([
				LocalGet(3),
				I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
				I32Sub,
				I32Const(WasmLayout.GC_BLOCK_FLAGS_OFFSET),
				I32Add,
				LocalGet(3),
				I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
				I32Sub,
				I32Const(WasmLayout.GC_BLOCK_FLAGS_OFFSET),
				I32Add,
				I32Load(0),
				I32Const(WasmLayout.GC_BLOCK_CLEAR_SCAN_MASK),
				I32And,
				I32Store(0)
			]);
		else
			WasmLinearGc.appendGcContainerOwner(body, 3, 1);
		body = body.concat([
			LocalGet(1),
			LocalGet(3),
			I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
			LocalGet(1),
			Return
		]);
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, type, [{type: I32}, {type: I32}, {type: I32}],
			body));
	}

	/** Element type recorded for storage holding `type` values; references start as dynamic storage. */
	public static function storageElementType(type:IrType):IrType
		return switch type {
			case I32, I64, F64, F32, Bool, Bytes, I8, U8, I16, U16, U32, U64: type;
			default: Dyn;
		};

	/** Whether an array that keeps `element` stores only scalars, which the collector does not scan. */
	static function holdsNoReferences(element:IrType):Bool
		return switch element {
			case I32, I64, F64, F32, Bool, I8, U8, I16, U16, U32, U64: true;
			default: false;
		};

	static function copyElementType(builder:WasmFunctionBuilder, target:WasmLocalRef, source:WasmLocalRef):Void {
		builder.localGet(target);
		builder.localGet(source);
		builder.emit(I32Load(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET));
		builder.emit(I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET));
	}

	/**
	 * The runtime function `__array_<operation>_<kind>` for a typed array kind, defined from its storage type, or null for
	 * any other name. `stringEqual` gives String equality, which a search of String elements compares with.
	 */
	public static function define(module:WasmModule, name:String, symbol:String, allocator:Int,
			stringEqual:() -> Int, failure:WasmLinearFailure):Null<Int> {
		var parts = IrArrayNatives.parse(symbol);
		if (parts == null)
			return null;
		var element = parts.element,
			search = (switch element {
				case Bytes: true;
				default: false;
			}) ? stringEqual() : null;
		return switch parts.operation {
			case "alloc": addArrayAllocator(module, name, element, allocator);
			case "copy": addArrayCopy(module, name, element, allocator);
			case "slice": addArraySlice(module, name, element, allocator);
			case "concat": addArrayConcat(module, name, element, allocator);
			case "splice": addArraySplice(module, name, element, allocator);
			case "index_of": addArrayIndexOf(module, name, element, search);
			case "remove": addArrayRemove(module, name, element, search);
			case "push": addArrayPush(module, name, element, allocator);
			case "unshift": addArrayUnshift(module, name, element, allocator);
			case "insert": addArrayInsert(module, name, element, allocator);
			case "resize": addArrayResize(module, name, element, allocator, failure);
			case "pop": addArrayPop(module, name, element, failure);
			case "shift": addArrayShift(module, name, element, failure);
			case "reverse": addArrayReverse(module, name, element);
			default: null;
		};
	}
}

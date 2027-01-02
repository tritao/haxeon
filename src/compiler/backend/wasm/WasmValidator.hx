package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmCatchClause;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmRefType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmStorageType;
import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmCompositeType;
import compiler.backend.wasm.WasmTypes.WasmTypeGroup;
import compiler.backend.wasm.WasmTypes.WasmTypeEquality;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmGlobal;
import compiler.core.InternalError;

private typedef WasmControl = {
	final kind:Int;
	final result:Null<WasmValueType>;
	final height:Int;
}

/** Target-level structural validation before bytes reach an embedding runtime. */
class WasmValidator {
	/** Control kind of a block that starts in unreachable code. */
	static inline final DEAD_FRAME = 5;

	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	public static function validate(module:WasmModule):Void {
		module.ensureFlattened();
		validateTypes(module);
		if (module.exceptionTagType != null) {
			var tagType = module.exceptionTagType;
			if (tagType < 0 || tagType >= module.knownTypeCount())
				throw new InternalError('Wasm exception tag references invalid function type $tagType');
			var signature = module.knownFunctionTypeAt(tagType);
			if (signature.results.length != 0)
				throw new InternalError("Wasm exception tag function type must not have results");
		}
		var functionTypes = [for (index in 0...module.functionCount()) module.functionType(index)];
		var functions = module.functions,
			globals = module.globals,
			tableMin = module.tableMin,
			exceptionTagType = module.exceptionTagType;
		var unencoded = 0;
		for (fn in functions)
			if (fn.encodedBody == null)
				unencoded++;
		var threads = unencoded >= PARALLEL_MIN_FUNCTIONS
			? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1) {
			for (fn in functions)
				if (fn.encodedBody == null)
					validateFunction(fn, functionTypes, globals, module, tableMin, exceptionTagType);
		} else {
			compiler.core.Parallel.forEachWith(functions.length, threads, () -> 0, (index, _) -> {
				var fn = functions[index];
				if (fn.encodedBody == null)
					validateFunction(fn, functionTypes, globals, module, tableMin, exceptionTagType);
			}, 16);
		}
		for (entry in module.exports)
			if (entry.functionIndex < 0 || entry.functionIndex >= module.functionCount())
				throw new InternalError('Wasm export "${entry.name}" references function ${entry.functionIndex}');
		var start = module.start;
		if (start != null) {
			if (start < 0 || start >= module.functionCount())
				throw new InternalError('Wasm start references function $start');
			var startType = module.functionType(start);
			if (startType.parameters.length != 0 || startType.results.length != 0)
				throw new InternalError('Wasm start function must have no parameters or results');
		}
	}

	static function validateTypes(module:WasmModule):Void {
		var typeCount = module.knownTypeCount();
		var index = 0;
		for (group in module.types) {
			var size = switch group {
				case WasmTypeGroup.Single(_): 1;
				case RecGroup(types): types.length;
			};
			var typeLimit = index + size;
			for (_ in 0...size) {
				var subtype = module.knownTypeAt(index);
				if (subtype.supertypes.length > 1)
					throw new InternalError('Wasm type $index declares more than one supertype');
				for (supertype in subtype.supertypes)
					if (supertype < 0 || supertype >= typeCount)
						throw new InternalError('Wasm type $index references invalid supertype $supertype');
					else if (supertype >= index)
						throw new InternalError('Wasm type $index must reference an earlier supertype');
					else if (module.knownTypeAt(supertype).finalType)
						throw new InternalError('Wasm type $index extends final type $supertype');
					else if (!isCompositeSubtype(subtype.composite, module.knownTypeAt(supertype).composite, module))
						throw new InternalError('Wasm type $index is not a valid subtype of $supertype');
				switch subtype.composite {
					case Func(type):
						validateFunctionType(type, module, typeLimit);
					case Struct(fields):
						for (field in fields)
							validateStorageType(field.type, module, typeLimit);
					case Array(field):
						validateStorageType(field.type, module, typeLimit);
				}
				index++;
			}
		}
		for (index in 0...module.functionCount())
			validateFunctionType(module.functionType(index), module, typeCount);
		for (global in module.globals)
			validateValueType(global.type, module, typeCount);
	}

	static function validateFunctionType(type:WasmFunctionType, module:WasmModule, typeLimit:Int):Void {
		for (parameter in type.parameters)
			validateValueType(parameter, module, typeLimit);
		for (result in type.results)
			validateValueType(result, module, typeLimit);
	}

	static function validateStorageType(type:WasmStorageType, module:WasmModule, typeLimit:Int):Void {
		switch type {
			case Value(value):
				validateValueType(value, module, typeLimit);
			case I8, I16:
		}
	}

	static function validateValueType(type:WasmValueType, module:WasmModule, typeLimit:Int):Void {
		switch type {
			case Ref(refType):
				validateHeapType(refType.heap, module, typeLimit);
			default:
		}
	}

	static function validateHeapType(type:WasmHeapType, module:WasmModule, typeLimit:Int):Void {
		switch type {
			case Type(index):
				if (index < 0 || index >= typeLimit)
					throw new InternalError('Wasm reference uses invalid heap type index $index');
			default:
		}
	}

	static function validateFunction(fn:WasmFunction, functions:Array<WasmFunctionType>, globals:Array<WasmGlobal>,
			module:WasmModule, tableMin:Null<Int>,
			tagType:Null<Int>):Void {
		var labels:Array<{isIf:Bool, result:Null<WasmValueType>}> = [],
			localCount = fn.type.parameters.length + fn.locals.length;
		for (result in fn.type.results)
			validateValueType(result, module, module.knownTypeCount());
		for (local in fn.locals)
			validateValueType(local.type, module, module.knownTypeCount());
		for (instruction in fn.body) {
			switch instruction {
				case Block(result), Loop(result), Try(result):
					if (result != null)
						validateValueType(result, module, module.knownTypeCount());
					labels.push({isIf: false, result: result});
				case TryTable(result, catches):
					if (result != null)
						validateValueType(result, module, module.knownTypeCount());
					for (clause in catches)
						switch clause {
							case Tag(tag, label):
								if (tagType == null || tag != 0)
									throw new InternalError('Wasm function ${fn.name} references an invalid exception tag $tag');
								validateDepth(fn, label, labels.length);
								var parameters = module.knownFunctionTypeAt(tagType).parameters,
									target = labels[labels.length - label - 1];
								if (parameters.length != (target.result == null ? 0 : 1)
									|| (target.result != null
									&& !isValueSubtype(parameters[0], target.result,
									module)))
									throw new InternalError('Wasm function ${fn.name} has an exception catch incompatible with label $label');
							case CatchAll(label):
								validateDepth(fn, label, labels.length);
								if (labels[labels.length - label - 1].result != null)
									throw new InternalError('Wasm function ${fn.name} has a catch-all incompatible with label $label');
						}
					labels.push({isIf: false, result: result});
				case If(result):
					if (result != null)
						validateValueType(result, module, module.knownTypeCount());
					labels.push({isIf: true, result: result});
				case Else:
					if (labels.length == 0 || !labels[labels.length - 1].isIf)
						throw new InternalError('Wasm function ${fn.name} has an else without an if');
				case Catch(tag):
					if (tagType == null || tag != 0)
						throw new InternalError('Wasm function ${fn.name} references an invalid exception tag $tag');
				case End:
					if (labels.length == 0)
						throw new InternalError('Wasm function ${fn.name} has an unmatched end');
					labels.pop();
				case Br(depth), BrIf(depth):
					if (depth < 0 || depth >= labels.length)
						throw new InternalError('Wasm function ${fn.name} has an invalid branch depth $depth');
				case BrTable(targets, defaultDepth):
					for (depth in targets)
						validateDepth(fn, depth, labels.length);
					validateDepth(fn, defaultDepth, labels.length);
				case LocalGet(index), LocalSet(index), LocalTee(index):
					if (index < 0 || index >= localCount)
						throw new InternalError('Wasm function ${fn.name} references invalid local $index');
				case Call(index):
					if (index < 0 || index >= functions.length)
						throw new InternalError('Wasm function ${fn.name} references invalid function $index');
				case CallIndirect(typeIndex):
					if (tableMin == null)
						throw new InternalError('Wasm function ${fn.name} uses call_indirect without a table');
					if (typeIndex < 0 || typeIndex >= module.knownTypeCount())
						throw new InternalError('Wasm function ${fn.name} references invalid indirect type $typeIndex');
					module.knownFunctionTypeAt(typeIndex);
				case GlobalGet(index), GlobalSet(index):
					if (index < 0 || index >= globals.length)
						throw new InternalError('Wasm function ${fn.name} references invalid global $index');
				case RefNull(heapType):
					validateHeapType(heapType, module, module.knownTypeCount());
				case RefTest(type), RefCast(type):
					validateHeapType(type.heap, module, module.knownTypeCount());
				case StructNew(typeIndex), StructNewDefault(typeIndex), StructGet(typeIndex, _),
					StructGetSigned(typeIndex, _),
					StructGetUnsigned(typeIndex, _), StructSet(typeIndex, _):
					structType(module, typeIndex);
					switch instruction {
						case StructGet(_, fieldIndex), StructGetSigned(_, fieldIndex), StructGetUnsigned(_, fieldIndex),
							StructSet(_, fieldIndex):
							structField(module, typeIndex, fieldIndex);
						default:
					}
				case ArrayNew(typeIndex), ArrayNewDefault(typeIndex), ArrayNewData(typeIndex, _), ArrayGet(typeIndex),
					ArrayGetSigned(typeIndex),
					ArrayGetUnsigned(typeIndex), ArraySet(typeIndex), ArrayFill(typeIndex):
					arrayType(module, typeIndex);
				case ArrayCopy(destinationTypeIndex, sourceTypeIndex):
					arrayType(module, destinationTypeIndex);
					arrayType(module, sourceTypeIndex);
				default:
			}
		}
		if (labels.length != 0)
			throw new InternalError('Wasm function ${fn.name} has ${labels.length} unclosed control blocks');
		validateStack(fn, functions, globals, module, tagType);
	}

	static function validateStack(fn:WasmFunction, functions:Array<WasmFunctionType>, globals:Array<WasmGlobal>,
			module:WasmModule, tagType:Null<Int>):Void {
		var locals:Array<WasmValueType> = fn.type.parameters.copy();
		for (local in fn.locals)
			locals.push(local.type);
		var stack:Array<WasmValueType> = [],
			controls:Array<WasmControl> = [],
			tagParameters = tagType == null ? [] : module.knownFunctionTypeAt(tagType).parameters,
			reachable = true;
		for (instruction in fn.body) {
			// Code after unreachable, br, return or throw has a polymorphic operand stack, so only its block
			// structure is tracked until the enclosing frame's else, catch or end restores reachability. Blocks
			// that start there are dead as a whole, including after their own end.
			if (!reachable) {
				var top = controls.length == 0 ? null : controls[controls.length - 1];
				switch instruction {
					case Block(_), Loop(_), Try(_), TryTable(_, _), If(_):
						controls.push({
							kind: DEAD_FRAME,
							result: null,
							height: stack.length
						});
						continue;
					case Else, Catch(_):
						if (top != null && top.kind == DEAD_FRAME)
							continue;
					case End:
						if (top != null && top.kind == DEAD_FRAME) {
							controls.pop();
							continue;
						}
					default:
						continue;
				}
			}
			switch instruction {
				case Unreachable:
					reachable = false;
				case Block(result):
					controls.push({
						kind: 0,
						result: result,
						height: stack.length
					});
				case Loop(result):
					controls.push({
						kind: 1,
						result: result,
						height: stack.length
					});
				case Try(result):
					controls.push({
						kind: 3,
						result: result,
						height: stack.length
					});
				case TryTable(result, catches):
					for (clause in catches)
						switch clause {
							case Tag(_, label):
								if (tagType == null)
									throw new InternalError('Wasm function ${fn.name} has a catch without an exception tag');
								validateLabelTypes(controls, label, module.knownFunctionTypeAt(tagType).parameters, fn,
									module);
							case CatchAll(label):
								validateLabelTypes(controls, label, [], fn, module);
						}
					controls.push({
						kind: 4,
						result: result,
						height: stack.length
					});
				case If(result):
					pop(stack, I32, fn);
					controls.push({
						kind: 2,
						result: result,
						height: stack.length
					});
				case Else:
					if (controls.length == 0 || controls[controls.length - 1].kind != 2)
						throw new InternalError('Wasm function ${fn.name} has an invalid else frame');
					var frame = controls[controls.length - 1];
					reset(stack, frame.height, frame.result, reachable, fn, module, false);
					reachable = true;
				case Catch(tag):
					if (tagType == null)
						throw new InternalError('Wasm function ${fn.name} references an invalid exception tag $tag');
					if (controls.length == 0 || controls[controls.length - 1].kind != 3)
						throw new InternalError('Wasm function ${fn.name} has a catch without a try');
					var catchFrame = controls[controls.length - 1];
					reset(stack, catchFrame.height, catchFrame.result, reachable, fn, module, false);
					for (parameter in tagParameters)
						stack.push(parameter);
					reachable = true;
				case End:
					var frame = controls.pop();
					if (frame == null)
						continue;
					reset(stack, frame.height, frame.result, reachable, fn, module, true);
					reachable = true;
				case Br(depth):
					validateBranch(stack, controls, depth, fn, module);
					reachable = false;
				case BrIf(depth):
					pop(stack, I32, fn);
					validateBranch(stack, controls, depth, fn, module);
				case BrTable(targets, defaultDepth):
					pop(stack, I32, fn);
					for (depth in targets)
						validateBranch(stack, controls, depth, fn, module);
					validateBranch(stack, controls, defaultDepth, fn, module);
					reachable = false;
				case Return:
					for (index in 0...fn.type.results.length)
						pop(stack, fn.type.results[fn.type.results.length - index - 1], fn, module);
					reachable = false;
				case Throw(tag):
					if (tagType == null || tag != 0)
						throw new InternalError('Wasm function ${fn.name} references an invalid exception tag $tag');
					if (reachable) {
						for (index in 0...tagParameters.length)
							pop(stack, tagParameters[tagParameters.length - index - 1], fn, module);
					}
					reachable = false;
				case Call(index):
					var type = functions[index];
					for (index in 0...type.parameters.length)
						pop(stack, type.parameters[type.parameters.length - index - 1], fn, module);
					for (result in type.results)
						stack.push(result);
				case CallIndirect(typeIndex):
					var type = module.knownFunctionTypeAt(typeIndex);
					pop(stack, I32, fn);
					for (index in 0...type.parameters.length)
						pop(stack, type.parameters[type.parameters.length - index - 1], fn, module);
					for (result in type.results)
						stack.push(result);
				case Drop:
					if (reachable)
						popAny(stack, fn);
				case MemoryCopy:
					if (reachable) {
						pop(stack, I32, fn);
						pop(stack, I32, fn);
						pop(stack, I32, fn);
					}
				case MemoryInit(dataIndex):
					if (dataIndex < 0 || dataIndex >= module.data.length || module.data[dataIndex].passive != true)
						throw new InternalError('Wasm function ${fn.name} uses memory.init with invalid passive data segment $dataIndex');
					if (reachable) {
						pop(stack, I32, fn);
						pop(stack, I32, fn);
						pop(stack, I32, fn);
					}
				case DataDrop(dataIndex):
					if (dataIndex < 0 || dataIndex >= module.data.length || module.data[dataIndex].passive != true)
						throw new InternalError('Wasm function ${fn.name} uses data.drop with invalid passive data segment $dataIndex');
				case MemoryFill:
					if (reachable) {
						pop(stack, I32, fn);
						pop(stack, I32, fn);
						pop(stack, I32, fn);
					}
				case MemorySize:
					if (reachable)
						stack.push(I32);
				case MemoryGrow:
					if (reachable) {
						pop(stack, I32, fn);
						stack.push(I32);
					}
				case LocalGet(index):
					if (reachable)
						stack.push(locals[index]);
				case LocalSet(index):
					if (reachable) {
						var actual = popAny(stack, fn);
						if (!isValueSubtype(actual, locals[index], module))
							throw new InternalError('Wasm function ${fn.name} local $index expects ${locals[index]}, got $actual');
					}
				case LocalTee(index):
					if (reachable) {
						pop(stack, locals[index], fn, module);
						stack.push(locals[index]);
					}
				case GlobalGet(index):
					if (reachable)
						stack.push(globals[index].type);
				case GlobalSet(index):
					if (reachable)
						pop(stack, globals[index].type, fn, module);
				case I32Load(_), I32Load8S(_), I32Load8U(_), I32Load16S(_), I32Load16U(_):
					if (reachable) {
						pop(stack, I32, fn);
						stack.push(I32);
					}
				case I64Load(_):
					if (reachable) {
						pop(stack, I32, fn);
						stack.push(I64);
					}
				case F32Load(_):
					if (reachable) {
						pop(stack, I32, fn);
						stack.push(F32);
					}
				case F64Load(_):
					if (reachable) {
						pop(stack, I32, fn);
						stack.push(F64);
					}
				case I32Store(_), I32ScalarStore(_), I32Store8(_), I32Store16(_):
					if (reachable) {
						pop(stack, I32, fn);
						pop(stack, I32, fn);
					}
				case I64Store(_), I64ScalarStore(_):
					if (reachable) {
						pop(stack, I64, fn);
						pop(stack, I32, fn);
					}
				case F32Store(_):
					if (reachable) {
						pop(stack, F32, fn);
						pop(stack, I32, fn);
					}
				case F64Store(_):
					if (reachable) {
						pop(stack, F64, fn);
						pop(stack, I32, fn);
					}
				case I32Const(_):
					if (reachable)
						stack.push(I32);
				case I64Const(_):
					if (reachable)
						stack.push(I64);
				case F32Const(_):
					if (reachable)
						stack.push(F32);
				case F64Const(_):
					if (reachable)
						stack.push(F64);
				case I32Add, I32Sub, I32Mul, I32DivS, I32RemS, I32And, I32Xor, I32Or, I32Shl, I32ShrS, I32ShrU, I32Eq,
					I32LtS, I32LeS, I32DivU, I32RemU, I32LtU, I32LeU:
					binary(stack, I32, I32, fn);
				case I64Add, I64Sub, I64Mul, I64DivS, I64RemS, I64And, I64Xor, I64Or, I64Shl, I64ShrS, I64ShrU, I64DivU,
					I64RemU:
					binary(stack, I64, I64, fn);
				case I64Eq, I64LtS, I64LtU, I64LeS, I64LeU:
					binary(stack, I64, I32, fn);
				case F32Add, F32Sub, F32Mul, F32Div:
					binary(stack, F32, F32, fn);
				case F64Add, F64Sub, F64Mul, F64Div, F64Min, F64Max:
					binary(stack, F64, F64, fn);
				case F32Abs, F32Ceil, F32Floor, F32Trunc, F32Nearest, F32Sqrt:
					pop(stack, F32, fn);
					if (reachable)
						stack.push(F32);
				case F64Ceil, F64Floor, F64Trunc, F64Nearest, F64Sqrt, F64Abs:
					pop(stack, F64, fn);
					if (reachable)
						stack.push(F64);
				case Select:
					pop(stack, I32, fn);
					var falseVal = popAny(stack, fn);
					var trueVal = popAny(stack, fn);
					if (reachable)
						stack.push(trueVal != null ? trueVal : falseVal);
				case SelectTyped(type):
					pop(stack, I32, fn);
					pop(stack, type, fn);
					pop(stack, type, fn);
					if (reachable)
						stack.push(type);
				case F32Eq, F32Lt, F32Le:
					binary(stack, F32, I32, fn);
				case F64Eq, F64Lt, F64Le:
					binary(stack, F64, I32, fn);
				case I32Eqz:
					pop(stack, I32, fn);
					if (reachable)
						stack.push(I32);
				case I64Eqz:
					pop(stack, I64, fn);
					if (reachable)
						stack.push(I32);
				case F64ConvertI32S, F64ConvertI32U:
					pop(stack, I32, fn);
					if (reachable)
						stack.push(F64);
				case F64ConvertI64S, F64ConvertI64U:
					pop(stack, I64, fn);
					if (reachable)
						stack.push(F64);
				case I64ExtendI32S, I64ExtendI32U:
					pop(stack, I32, fn);
					if (reachable)
						stack.push(I64);
				case F64PromoteF32:
					pop(stack, F32, fn);
					if (reachable)
						stack.push(F64);
				case F32DemoteF64:
					pop(stack, F64, fn);
					if (reachable)
						stack.push(F32);
				case I32WrapI64:
					pop(stack, I64, fn);
					if (reachable)
						stack.push(I32);
				case I32FromF64:
					pop(stack, F64, fn);
					if (reachable)
						stack.push(I32);
				case I64FromF64:
					pop(stack, F64, fn);
					if (reachable)
						stack.push(I64);
				case I32ReinterpretF32:
					pop(stack, F32, fn);
					if (reachable)
						stack.push(I32);
				case F32ReinterpretI32:
					pop(stack, I32, fn);
					if (reachable)
						stack.push(F32);
				case I64ReinterpretF64:
					pop(stack, F64, fn);
					if (reachable)
						stack.push(I64);
				case F64ReinterpretI64:
					pop(stack, I64, fn);
					if (reachable)
						stack.push(F64);
				case RefNull(heapType):
					if (reachable)
						stack.push(Ref({nullable: true, heap: heapType}));
				case RefIsNull:
					if (reachable) {
						popReference(stack, fn);
						stack.push(I32);
					}
				case RefEq:
					if (reachable) {
						var right = popReference(stack, fn),
							left = popReference(stack, fn);
						if (!isHeapSubtype(left.heap, Eq, module) || !isHeapSubtype(right.heap, Eq, module))
							throw new InternalError('Wasm function ${fn.name} uses ref.eq with a non-equatable reference');
						stack.push(I32);
					}
				case RefTest(_):
					if (reachable) {
						popReference(stack, fn);
						stack.push(I32);
					}
				case RefCast(type):
					if (reachable) {
						popReference(stack, fn);
						stack.push(Ref(type));
					}
				case StructNew(typeIndex):
					var fields = structType(module, typeIndex);
					if (reachable) {
						for (index in 0...fields.length)
							pop(stack, storageValue(fields[fields.length - index - 1].type), fn, module);
						stack.push(nonNullTypeRef(typeIndex));
					}
				case StructNewDefault(typeIndex):
					for (field in structType(module, typeIndex))
						if (!isDefaultable(field.type))
							throw new InternalError('Wasm function ${fn.name} uses struct.new_default with a non-defaultable field');
					if (reachable)
						stack.push(nonNullTypeRef(typeIndex));
				case StructGet(typeIndex, fieldIndex):
					var field = structField(module, typeIndex, fieldIndex);
					if (reachable) {
						popTypedReference(stack, typeIndex, fn, module);
						stack.push(unpackedValue(field.type, 0, fn));
					}
				case StructGetSigned(typeIndex, fieldIndex):
					var field = structField(module, typeIndex, fieldIndex);
					if (reachable) {
						popTypedReference(stack, typeIndex, fn, module);
						stack.push(unpackedValue(field.type, 1, fn));
					}
				case StructGetUnsigned(typeIndex, fieldIndex):
					var field = structField(module, typeIndex, fieldIndex);
					if (reachable) {
						popTypedReference(stack, typeIndex, fn, module);
						stack.push(unpackedValue(field.type, 2, fn));
					}
				case StructSet(typeIndex, fieldIndex):
					var field = structField(module, typeIndex, fieldIndex);
					if (!field.mutable)
						throw new InternalError('Wasm function ${fn.name} writes an immutable struct field');
					if (reachable) {
						pop(stack, storageValue(field.type), fn, module);
						popTypedReference(stack, typeIndex, fn, module);
					}
				case ArrayNew(typeIndex):
					var field = arrayType(module, typeIndex);
					if (reachable) {
						pop(stack, I32, fn);
						pop(stack, storageValue(field.type), fn, module);
						stack.push(nonNullTypeRef(typeIndex));
					}
				case ArrayNewDefault(typeIndex):
					var field = arrayType(module, typeIndex);
					if (!isDefaultable(field.type))
						throw new InternalError('Wasm function ${fn.name} uses array.new_default with a non-defaultable element type');
					if (reachable) {
						pop(stack, I32, fn);
						stack.push(nonNullTypeRef(typeIndex));
					}
				case ArrayNewData(typeIndex, dataIndex):
					var field = arrayType(module, typeIndex);
					if (!isNumericStorage(field.type))
						throw new InternalError('Wasm function ${fn.name} uses array.new_data with a reference element type');
					if (dataIndex < 0 || dataIndex >= module.data.length || module.data[dataIndex].passive != true)
						throw new InternalError('Wasm function ${fn.name} uses array.new_data with invalid passive data segment $dataIndex');
					if (reachable) {
						pop(stack, I32, fn);
						pop(stack, I32, fn);
						stack.push(nonNullTypeRef(typeIndex));
					}
				case ArrayGet(typeIndex):
					var field = arrayType(module, typeIndex);
					if (reachable) {
						pop(stack, I32, fn);
						popTypedReference(stack, typeIndex, fn, module);
						stack.push(unpackedValue(field.type, 0, fn));
					}
				case ArrayGetSigned(typeIndex):
					var field = arrayType(module, typeIndex);
					if (reachable) {
						pop(stack, I32, fn);
						popTypedReference(stack, typeIndex, fn, module);
						stack.push(unpackedValue(field.type, 1, fn));
					}
				case ArrayGetUnsigned(typeIndex):
					var field = arrayType(module, typeIndex);
					if (reachable) {
						pop(stack, I32, fn);
						popTypedReference(stack, typeIndex, fn, module);
						stack.push(unpackedValue(field.type, 2, fn));
					}
				case ArraySet(typeIndex):
					var field = arrayType(module, typeIndex);
					if (!field.mutable)
						throw new InternalError('Wasm function ${fn.name} writes an immutable array element');
					if (reachable) {
						pop(stack, storageValue(field.type), fn, module);
						pop(stack, I32, fn);
						popTypedReference(stack, typeIndex, fn, module);
					}
				case ArrayLen:
					if (reachable) {
						var reference = popReference(stack, fn);
						if (!isArrayReference(reference, module))
							throw new InternalError('Wasm function ${fn.name} uses array.len with a non-array reference');
						stack.push(I32);
					}
				case ArrayFill(typeIndex):
					var field = arrayType(module, typeIndex);
					if (!field.mutable)
						throw new InternalError('Wasm function ${fn.name} fills an immutable array element');
					if (reachable) {
						pop(stack, I32, fn);
						pop(stack, storageValue(field.type), fn, module);
						pop(stack, I32, fn);
						popTypedReference(stack, typeIndex, fn, module);
					}
				case ArrayCopy(destinationTypeIndex, sourceTypeIndex):
					var destination = arrayType(module, destinationTypeIndex),
						source = arrayType(module, sourceTypeIndex);
					if (!destination.mutable || !isStorageSubtype(source.type, destination.type, module))
						throw new InternalError('Wasm function ${fn.name} uses array.copy with incompatible array element types');
					if (reachable) {
						pop(stack, I32, fn);
						pop(stack, I32, fn);
						popTypedReference(stack, sourceTypeIndex, fn, module);
						pop(stack, I32, fn);
						popTypedReference(stack, destinationTypeIndex, fn, module);
					}
				case Nop:
			}
		}
		if (controls.length != 0)
			throw new InternalError('Wasm function ${fn.name} has unclosed stack control frames');
		if (reachable) {
			if (stack.length != fn.type.results.length)
				throw new InternalError('Wasm function ${fn.name} leaves ${stack.length} stack values for ${fn.type.results.length} results');
			for (index in 0...fn.type.results.length)
				pop(stack, fn.type.results[fn.type.results.length - index - 1], fn, module);
		}
	}

	static function binary(stack:Array<WasmValueType>, input:WasmValueType, output:WasmValueType,
			fn:WasmFunction):Void {
		pop(stack, input, fn);
		pop(stack, input, fn);
		stack.push(output);
	}

	static function structType(module:WasmModule, typeIndex:Int):Array<WasmFieldType> {
		if (typeIndex < 0 || typeIndex >= module.knownTypeCount())
			throw new InternalError('Wasm instruction references invalid struct type $typeIndex');
		return switch module.knownTypeAt(typeIndex).composite {
			case Struct(fields): fields;
			default: throw new InternalError('Wasm type $typeIndex is not a struct type');
		};
	}

	static function structField(module:WasmModule, typeIndex:Int, fieldIndex:Int):WasmFieldType {
		var fields = structType(module, typeIndex);
		if (fieldIndex < 0 || fieldIndex >= fields.length)
			throw new InternalError('Wasm struct type $typeIndex has no field $fieldIndex');
		return fields[fieldIndex];
	}

	static function arrayType(module:WasmModule, typeIndex:Int):WasmFieldType {
		if (typeIndex < 0 || typeIndex >= module.knownTypeCount())
			throw new InternalError('Wasm instruction references invalid array type $typeIndex');
		return switch module.knownTypeAt(typeIndex).composite {
			case Array(field): field;
			default: throw new InternalError('Wasm type $typeIndex is not an array type');
		};
	}

	static function storageValue(type:WasmStorageType):WasmValueType
		return switch type {
			case Value(value): value;
			case I8, I16: I32;
		};

	static function unpackedValue(type:WasmStorageType, mode:Int, fn:WasmFunction):WasmValueType {
		return switch type {
			case Value(value) if (mode == 0): value;
			case I8 if (mode == 1 || mode == 2): I32;
			case I16 if (mode == 1 || mode == 2): I32;
			case I8, I16:
				throw new InternalError('Wasm function ${fn.name} uses a packed-field access with the wrong signedness');
			case Value(_):
				throw new InternalError('Wasm function ${fn.name} uses a packed-field access on an unpacked field');
		};
	}

	/** Packed or numeric storage, the element types a data segment can initialize. */
	static function isNumericStorage(type:WasmStorageType):Bool
		return switch type {
			case I8, I16: true;
			case Value(Ref(_)): false;
			case Value(_): true;
		};

	static function isDefaultable(type:WasmStorageType):Bool
		return switch type {
			case I8, I16: true;
			case Value(I32), Value(I64), Value(F32), Value(F64): true;
			case Value(Ref(refType)): refType.nullable;
		};

	static function isStorageSubtype(actual:WasmStorageType, expected:WasmStorageType, module:WasmModule):Bool {
		return switch [actual, expected] {
			case [I8, I8], [I16, I16]: true;
			case [Value(actualType), Value(expectedType)]: isValueSubtype(actualType, expectedType, module);
			default: false;
		};
	}

	static function isCompositeSubtype(actual:WasmCompositeType, expected:WasmCompositeType, module:WasmModule):Bool {
		return switch [actual, expected] {
			case [Struct(actualFields), Struct(expectedFields)]:
				if (actualFields.length < expectedFields.length) false;
				else {
					var matches = true;
					for (index in 0...expectedFields.length)
						if (!isFieldSubtype(actualFields[index], expectedFields[index], module))
							matches = false;
					matches;
				}
			case [Array(actualField), Array(expectedField)]: isFieldSubtype(actualField, expectedField, module);
			case [Func(actualType), Func(expectedType)]:
				actualType.parameters.length == expectedType.parameters.length
					&& actualType.results.length == expectedType.results.length
					&& resultTypesSubtype(expectedType.parameters, actualType.parameters, module)
					&& resultTypesSubtype(actualType.results, expectedType.results, module);
			default: false;
		};
	}

	static function resultTypesSubtype(actual:Array<WasmValueType>, expected:Array<WasmValueType>,
			module:WasmModule):Bool {
		if (actual.length != expected.length)
			return false;
		for (index in 0...actual.length)
			if (!isValueSubtype(actual[index], expected[index], module))
				return false;
		return true;
	}

	static function isFieldSubtype(actual:WasmFieldType, expected:WasmFieldType, module:WasmModule):Bool {
		return isStorageSubtype(actual.type, expected.type, module)
			&& (!actual.mutable || !expected.mutable || isStorageSubtype(expected.type, actual.type, module));
	}

	static function nonNullTypeRef(typeIndex:Int):WasmValueType
		return Ref({nullable: false, heap: Type(typeIndex)});

	static function popReference(stack:Array<WasmValueType>, fn:WasmFunction):WasmRefType {
		return switch popAny(stack, fn) {
			case Ref(type): type;
			default: throw new InternalError('Wasm function ${fn.name} expected a reference on the value stack');
		};
	}

	static function popTypedReference(stack:Array<WasmValueType>, typeIndex:Int, fn:WasmFunction,
			module:WasmModule):Void {
		var type = popReference(stack, fn);
		if (!isHeapSubtype(type.heap, Type(typeIndex), module))
			throw new InternalError('Wasm function ${fn.name} expected a reference to heap type $typeIndex, got $type');
	}

	static function isArrayReference(type:WasmRefType, module:WasmModule):Bool {
		return isHeapSubtype(type.heap, Array, module);
	}

	static function pop(stack:Array<WasmValueType>, expected:WasmValueType, fn:WasmFunction, ?module:WasmModule):Void {
		var actual = popAny(stack, fn);
		if (module == null ? !standsFor(actual, expected) : !isValueSubtype(actual, expected, module))
			throw new InternalError('Wasm function ${fn.name} expected $expected on the value stack, got $actual');
	}

	static function isValueSubtype(actual:WasmValueType, expected:WasmValueType, module:WasmModule):Bool {
		return switch [actual, expected] {
			case [I32, I32], [I64, I64], [F32, F32], [F64, F64]: true;
			case [Ref(actualType), Ref(expectedType)]: (!actualType.nullable || expectedType.nullable)
				&& isHeapSubtype(actualType.heap, expectedType.heap,
				module);
			default: false;
		};
	}

	public static function isHeapSubtype(actual:WasmHeapType, expected:WasmHeapType, module:WasmModule):Bool {
		if (WasmTypeEquality.heapTypes(actual, expected))
			return true;
		return switch actual {
			case Type(index) if (index >= 0 && index < module.knownTypeCount()):
				switch expected {
					case Type(superIndex) if (superIndex >= 0 && superIndex < module.knownTypeCount()):
						module.isTypeSubtype(index, superIndex, []);
					case Any, Eq, I31, Struct, Array, Func, Extern, None, NoExtern, NoFunc, Exn, NoExn:
						var root:WasmHeapType = switch module.knownTypeAt(index).composite {
							case WasmCompositeType.Func(_): WasmHeapType.Func;
							case WasmCompositeType.Struct(_): WasmHeapType.Struct;
							case WasmCompositeType.Array(_): WasmHeapType.Array;
						};
						isHeapSubtype(root, expected, module);
					default: false;
				};
			case I31: (switch (expected) {
					case Eq: true;
					default: false;
				}) || (switch (expected) {
					case Any: true;
					default: false;
				});
			case Struct, Array: (switch (expected) {
					case Eq: true;
					default: false;
				}) || (switch (expected) {
					case Any: true;
					default: false;
				});
			case Eq: (switch (expected) {
					case Any: true;
					default: false;
				});
			case None: (switch (expected) {
					case Any: true;
					default: false;
				}) || (switch (expected) {
					case Eq: true;
					default: false;
				}) || (switch (expected) {
					case I31: true;
					default: false;
				}) || (switch (expected) {
					case Struct: true;
					default: false;
				}) || (switch (expected) {
					case Array: true;
					default: false;
				}) || (switch (expected) {
					case Type(index) if (index >= 0 && index < module.knownTypeCount()):
						!module.knownTypeAt(index).composite.match(WasmCompositeType.Func(_));
					default: false;
				});
			case NoFunc: (switch (expected) {
					case Func: true;
					default: false;
				});
			case NoExtern: (switch (expected) {
					case Extern: true;
					default: false;
				});
			case NoExn: (switch (expected) {
					case Exn: true;
					default: false;
				});
			default: false;
		};
	}

	/** Whether `actual` stands where `expected` is: the same type, or a non-null reference where a nullable one is. */
	static function standsFor(actual:WasmValueType, expected:WasmValueType):Bool
		return switch [actual, expected] {
			case [Ref(actualType), Ref(expectedType)]: (!actualType.nullable || expectedType.nullable)
				&& WasmTypeEquality.heapTypes(actualType.heap, expectedType.heap);
			default: WasmTypeEquality.valueTypes(actual, expected);
		};

	static function popAny(stack:Array<WasmValueType>, fn:WasmFunction):WasmValueType {
		var value = stack.pop();
		if (value == null)
			throw new InternalError('Wasm function ${fn.name} underflowed the value stack');
		return value;
	}

	static function reset(stack:Array<WasmValueType>, height:Int, result:Null<WasmValueType>, reachable:Bool,
			fn:WasmFunction, module:WasmModule,
			emitResult:Bool):Void {
		if (reachable) {
			var resultCount = result == null ? 0 : 1;
			if (stack.length < height + resultCount)
				throw new InternalError('Wasm function ${fn.name} ended a control frame with too few values (stack ${stack.length}, height $height, result $result)');
			if (stack.length > height + resultCount)
				throw new InternalError('Wasm function ${fn.name} ended a control frame with too many values (${stack.length}, expected ${height + resultCount})');
			if (result != null && !isValueSubtype(stack[height], result, module))
				throw new InternalError('Wasm function ${fn.name} ended a control frame with an incompatible result type');
		}
		while (stack.length > height)
			stack.pop();
		// A frame's result follows its `end` even when its body ends unreachable: only branches to it supply the value.
		if (emitResult && result != null)
			stack.push(result);
	}

	/** A branch to label `depth` must find the label's values on the stack: a loop's none, another frame's result. */
	static function validateBranch(stack:Array<WasmValueType>, controls:Array<WasmControl>, depth:Int, fn:WasmFunction,
			module:WasmModule):Void {
		var types = labelTypes(controls, depth, fn),
			base = controls.length == 0 ? 0 : controls[controls.length - 1].height;
		if (stack.length - base < types.length)
			throw new InternalError('Wasm function ${fn.name} branches to label $depth without its ${types.length} value(s)');
		for (index in 0...types.length)
			if (!isValueSubtype(stack[stack.length - types.length + index], types[index], module))
				throw new InternalError('Wasm function ${fn.name} branches to label $depth with a value of the wrong type');
	}

	/** A catch clause's label must take what the clause delivers: the tag's values, or none for a catch-all. */
	static function validateLabelTypes(controls:Array<WasmControl>, depth:Int, delivered:Array<WasmValueType>,
			fn:WasmFunction,
			module:WasmModule):Void {
		var types = labelTypes(controls, depth, fn);
		if (types.length != delivered.length)
			throw new InternalError('Wasm function ${fn.name} has a catch whose label $depth takes ${types.length} value(s), not ${delivered.length}');
		for (index in 0...types.length)
			if (!isValueSubtype(delivered[index], types[index], module))
				throw new InternalError('Wasm function ${fn.name} has a catch whose label $depth takes another type');
	}

	/** The values a branch to label `depth` carries: none to a loop's start, the result to any other frame's end. */
	static function labelTypes(controls:Array<WasmControl>, depth:Int, fn:WasmFunction):Array<WasmValueType> {
		if (depth < 0 || depth >= controls.length)
			throw new InternalError('Wasm function ${fn.name} branches to invalid stack depth $depth');
		var target = controls[controls.length - depth - 1];
		return target.kind == 1 || target.result == null ? [] : [target.result];
	}

	static function validateDepth(fn:WasmFunction, depth:Int, labelCount:Int):Void
		if (depth < 0 || depth >= labelCount)
			throw new InternalError('Wasm function ${fn.name} has an invalid branch-table depth $depth');
}

package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.backend.wasm.runtime.WasmDynamicCalls;

/**
 * Call, closure, virtual-dispatch, iterator-construction, C-native, and Int64-native lowering helpers split from
 * `WasmFunctionLower`.
 */
@:allow(compiler.backend.wasm.lower)
class WasmCallLower {
	static function lowerStaticClosure(lower:WasmFunctionLower,
			body:Array<WasmInstruction>,
			row:Int,
			values:Map<Int, Int>,
			functions:SymbolMap<Int>):Void {
		var ir = lower.ir, context = lower.context;
		var output = ir.value(ir.output(row)), name = ir.symbol(row);
		var functionIndex = functions.get(name.symbolId());
		if (functionIndex == null) throw new InternalError('Wasm closure target "$name" is not emitted');
		var tableSlot = context.tableSlots.get(name.name);
		if (tableSlot == null) throw new InternalError('Wasm closure target "$name" has no stable table slot');
		var calls = context.representation.calls,
			represented = calls == null ? UseDefault : calls.staticClosure(name.name,
				output.type,
				context.tableSlots,
				WasmFunctionLower.requiredLocal(values, output.id));
		if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
			var descriptor = context.representation.model.staticClosureDescriptor(name.name, output.type);
			if (descriptor == null) throw new InternalError('Missing static closure descriptor for $name');
			WasmFunctionLower.emit(body, [
				I32Const(descriptor | 1),
				LocalSet(WasmFunctionLower.requiredLocal(values, output.id))
			]);
		}
	}

	static function lowerCallClosure(lower:WasmFunctionLower,
			body:Array<WasmInstruction>,
			row:Int,
			values:Map<Int, Int>,
			closureTypes:Map<Int, WasmClosureTypes>):Void {
		var ir = lower.ir, context = lower.context;
		var output = ir.value(ir.output(row)),
			closure = ir.value(ir.operand(row, 0)),
			arguments = ir.operandValues(row, 1);
		var typeInfo = closureTypes.get(IrTypeIds.id(closure.type));
		if (typeInfo == null)
			throw new InternalError('Wasm closure type ${compiler.ir.IrTypeIdentity.text(closure.type)} has no indirect signature');
		var model = context.representation.model;
		if (model.hasScalarClosure(closure.type)) {
			if (typeInfo.instanceType == null) throw new InternalError("Scalar closure has no instance ABI");
			WasmFunctionLower.emit(body,
				model.scalarClosureCall(closure.type, typeInfo.staticType, typeInfo.instanceType,
				WasmFunctionLower.requiredLocal(values,
				closure.id), output, (switch (output.type) {
					case Void:
						true;
					default:
						false;
				}) ? -1 : WasmFunctionLower.requiredLocal(values, output.id),
					[for (argument in arguments) WasmFunctionLower.requiredLocal(values, argument.id)]));
			return;
		}
		var calls = context.representation.calls,
			instanceType = typeInfo.instanceType,
			destination = (switch (output.type) {
				case Void:
					true;
				default:
					false;
			}) ? -1 : WasmFunctionLower.requiredLocal(values, output.id),
				represented = calls == null ? UseDefault : calls.callClosure(typeInfo.staticType,
				instanceType,
				arguments,
				WasmFunctionLower.requiredLocal(values, closure.id),
				destination,
				[for (argument in arguments) WasmFunctionLower.requiredLocal(values, argument.id)]);
		if (WasmFunctionLower.emitIfHandled(body, represented)) {} else if (instanceType == null) {
			for (argument in arguments) body.push(LocalGet(WasmFunctionLower.requiredLocal(values, argument.id)));
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, closure.id)));
			body.push(I32Const(-2));
			body.push(I32And);
			body.push(I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET));
			body.push(CallIndirect(typeInfo.staticType));
			if ((switch (output.type) {
				case Void:
					false;
				default:
					true;
			})) body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
		} else {
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, closure.id)));
			body.push(I32Const(1));
			body.push(I32And);
			body.push(If(null));
			for (argument in arguments) body.push(LocalGet(WasmFunctionLower.requiredLocal(values, argument.id)));
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, closure.id)));
			body.push(I32Const(-2));
			body.push(I32And);
			body.push(I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET));
			body.push(CallIndirect(typeInfo.staticType));
			if ((switch (output.type) {
				case Void:
					false;
				default:
					true;
			})) body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
			body.push(Else);
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, closure.id)));
			body.push(I32Load(WasmLayout.CLOSURE_RECEIVER_OFFSET));
			for (argument in arguments) body.push(LocalGet(WasmFunctionLower.requiredLocal(values, argument.id)));
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, closure.id)));
			body.push(I32Load(WasmLayout.CLOSURE_FUNCTION_OFFSET));
			body.push(CallIndirect(instanceType));
			if ((switch (output.type) {
				case Void:
					false;
				default:
					true;
			})) body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
			body.push(End);
		}
	}

	static function lowerInstanceClosure(lower:WasmFunctionLower,
			body:Array<WasmInstruction>,
			row:Int,
			values:Map<Int, Int>,
			functions:SymbolMap<Int>,
			allocator:Int):Void {
		var ir = lower.ir, context = lower.context;
		var output = ir.value(ir.output(row)), name = ir.symbol(row), receiver = ir.value(ir.operand(row, 0));
		var functionIndex = functions.get(name.symbolId());
		if (functionIndex == null)
			throw new InternalError('Wasm instance closure target "$name" is not emitted');
		var tableSlot = context.tableSlots.get(name.name);
		if (tableSlot == null)
			throw new InternalError('Wasm instance closure target "$name" has no stable table slot');
		var calls = context.representation.calls,
			represented = calls == null ? UseDefault : calls.instanceClosure(name.name,
				output.type,
				context.tableSlots,
				WasmFunctionLower.requiredLocal(values, receiver.id),
				WasmFunctionLower.requiredLocal(values, output.id));
		if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
			var signature:Null<Int> = name.name == WasmDynamicCalls.VARARGS_TARGET
				? -1 : context.representation.model.closureSignatureId(output.type);
			if (signature == null)
				throw new InternalError("Missing Wasm32 closure signatures");
			WasmFunctionLower.emit(body,
				[
					I32Const(WasmLayout.CLOSURE_SIZE),
					Call(allocator),
					LocalTee(WasmFunctionLower.requiredLocal(values, output.id)),
					I32Const(WasmLayout.CLOSURE_TYPE_ID),
					I32Store(0),
					LocalGet(WasmFunctionLower.requiredLocal(values, output.id)),
					I32Const(signature),
					I32Store(WasmLayout.CLOSURE_SIGNATURE_OFFSET),
					LocalGet(WasmFunctionLower.requiredLocal(values, output.id)),
					I32Const(tableSlot),
					I32Store(WasmLayout.CLOSURE_FUNCTION_OFFSET),
					LocalGet(WasmFunctionLower.requiredLocal(values, output.id)),
					LocalGet(WasmFunctionLower.requiredLocal(values, receiver.id)),
					I32Store(WasmLayout.CLOSURE_RECEIVER_OFFSET)
				]);
		}
	}

	static function lowerMethodCall(lower:WasmFunctionLower,
			body:Array<WasmInstruction>,
			row:Int,
			values:Map<Int, Int>,
			functions:SymbolMap<Int>,
			isNonNull:Bool):Void {
		var ir = lower.ir, context = lower.context;
		var output = ir.value(ir.output(row)),
			object = ir.value(ir.operand(row, 0)),
			methodName = IrSymbol.at(ir.aux(row) >> 1).name,
			arguments = ir.operandValues(row, 1);
		// Dispatch must fail as a Haxe exception before reading the receiver's type or calling its method.
		if (!isNonNull) WasmFunctionLower.emit(body, lower.nullAccessCheck(object, values));
		var model = context.representation.model;
		if (model.hasScalarVirtual(object.type, methodName)) {
			WasmFunctionLower.emit(body, model.scalarVirtualCall(object,
				methodName, WasmFunctionLower.requiredLocal(values, object.id), output, (switch (output.type) {
					case Void:
						true;
					default:
						false;
				}) ? -1 : WasmFunctionLower.requiredLocal(values, output.id), arguments,
					[for (argument in arguments) WasmFunctionLower.requiredLocal(values,
					argument.id)]));
			return;
		}
		switch object.type {
			case Obj(objectNameSym): var objectName = objectNameSym.name();
				var targets = classVirtualTargets(context.program,
					objectName, methodName, functions),
					calls = context.representation.calls,
					represented = targets.length == 0 || calls == null
						? UseDefault : calls.virtualCall(output,
						object, arguments, targets, WasmFunctionLower.requiredLocal(values,
						object.id), (switch (output.type) {
							case Void:
								true;
							default:
								false;
						}) ? -1 : WasmFunctionLower.requiredLocal(values,
							output.id),
							[for (argument in arguments) WasmFunctionLower.requiredLocal(values, argument.id)]);
				if (WasmFunctionLower.emitIfHandled(body, represented)) {} else if (targets.length == 0) {
					var functionName = findMethod(context.program,
						objectName, methodName),
						functionIndex:Null<Int> = null;
					if (functionName != null) {
						var functionId = SymbolTable.known(functionName);
						if (!functionId.isNone())
							functionIndex = functions.get(functionId);
					}
					if (functionIndex == null) {
						// Dispatch reaches the methods of constructed classes only (IrReachability): no class that could receive
						// this call has an instance, so like an interface method without an implementation it traps.
						body.push(Unreachable);
					} else {
						body.push(LocalGet(WasmFunctionLower.requiredLocal(values, object.id)));
						for (argument in arguments)
							body.push(LocalGet(WasmFunctionLower.requiredLocal(values, argument.id)));
						body.push(Call(functionIndex));
						if ((switch (output.type) {
							case Void:
								false;
							default:
								true;
						})) body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
					}
				} else {
					for (index in 0...targets.length) {
						var target = targets[index];
						WasmFunctionLower.emit(body,
							[
								LocalGet(WasmFunctionLower.requiredLocal(values, object.id)),
								I32Load(0),
								I32Const(lower.typeId(Obj(SymbolTable.intern(target.typeName)))),
								I32Eq,
								If(null),
								LocalGet(WasmFunctionLower.requiredLocal(values, object.id))
							]);
						for (argument in arguments)
							body.push(LocalGet(WasmFunctionLower.requiredLocal(values, argument.id)));
						body.push(Call(target.functionIndex));
						if ((switch (output.type) {
							case Void:
								false;
							default:
								true;
						})) body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
						if (index < targets.length - 1) body.push(Else);
						else WasmFunctionLower.emit(body, [Else, Unreachable]);
					}
					for (_ in targets) body.push(End);
				}
			default:
				// An interface call is a call of its dispatch entry (IrInterfaceDispatch), so no receiver here is an interface value.
				throw new InternalError('Wasm method call requires an object receiver, not ${compiler.ir.IrTypeIdentity.text(object.type)} (.$methodName)');
		}
	}

	static function lowerCall(lower:WasmFunctionLower,
			body:Array<WasmInstruction>,
			row:Int,
			values:Map<Int, Int>,
			functions:SymbolMap<Int>,
			allocator:Int):Void {
		var ir = lower.ir, context = lower.context;
		var output = ir.value(ir.output(row)), name = ir.symbol(row), arguments = ir.operandValues(row, 0);
		var model = context.representation.model;
		if (name.name == "__dynamic_equal"
			&& arguments.length == 2
			&& (lower.nullValues.exists(arguments[0].id) || lower.nullValues.exists(arguments[1].id))) {
			var other = lower.nullValues.exists(arguments[0].id) ? arguments[1] : arguments[0],
				nullEquality = model.nullEquality(WasmFunctionLower.requiredLocal(values, other.id),
					WasmFunctionLower.requiredLocal(values, output.id));
			if (nullEquality != null) {
				WasmFunctionLower.emit(body, nullEquality);
				return;
			}
		}
		var intrinsic = name.intrinsic();
		if (name.name == compiler.ir.IrRuntimeFailure.NAME) {
			// A check the IR makes itself fails as the runtime's own checks do (ADR 0033), with its kind and message.
			var raise = context.representation.values.raiseFunction();
			WasmFunctionLower.emit(body, lower.failWith(raise == null ? null : [
				LocalGet(WasmFunctionLower.requiredLocal(values, arguments[0].id)),
				LocalGet(WasmFunctionLower.requiredLocal(values, arguments[1].id)),
				Call(raise)
			], 0));
			return;
		}
		if (name.name == compiler.ir.passes.objects.IrClassTypeTests.CLASS_ID) {
			WasmFunctionLower.emit(body,
				model.objectClassId(WasmFunctionLower.requiredLocal(values, arguments[0].id),
				WasmFunctionLower.requiredLocal(values, output.id)));
			return;
		}
		if (intrinsic == compiler.ir.IrIntrinsic.LaneReferencePack
			|| intrinsic == compiler.ir.IrIntrinsic.LaneReferenceUnpack) {
			var unpack = intrinsic == compiler.ir.IrIntrinsic.LaneReferenceUnpack;
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[0].id)));
			WasmFunctionLower.emit(body, model.referenceLane(unpack ? output.type : arguments[0].type, unpack));
			body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
			return;
		}
		if (name.intrinsic() == compiler.ir.IrIntrinsic.WasmScalarReturn) {
			for (argument in arguments) body.push(LocalGet(WasmFunctionLower.requiredLocal(values, argument.id)));
			return;
		}
		if (name.intrinsic() == compiler.ir.IrIntrinsic.WasmScalarRethrow) {
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[1].id)));
			body.push(If(null));
			if (context.runtimeNeutral && context.exceptionState != null) lower.emitNeutralThrow(body,
				WasmFunctionLower.requiredLocal(values, arguments[0].id),
				context.exceptionDepth + 1);
			else {
				var tag = context.exceptionTag;
				if (tag == null) body.push(Unreachable);
				else {
					body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[0].id)));
					body.push(Throw(tag));
				}
			}
			body.push(End);
			return;
		}
		if (model.hasScalarCall(name.name)) {
			var index = functions.get(name.symbolId());
			if (index == null) throw new InternalError('Missing scalar Wasm function "$name"');
			WasmFunctionLower.emit(body, model.scalarCall(name.name, output, arguments, (switch (output.type) {
				case Void:
					true;
				default:
					false;
			}) ? -1 : WasmFunctionLower.requiredLocal(values,
				output.id), [for (argument in arguments) WasmFunctionLower.requiredLocal(values, argument.id)], index));
			return;
		}
		var host = WasmModuleSupport.hostCNative(context.program, name.name);
		if (host != null) lowerCNativeCall(lower, body, output, host.name, arguments, values, functions);
		else {
			var runtimeName = name.name;
			for (native in context.program.natives) if (native.name == name.name) runtimeName = native.symbol;
			if (runtimeName == "__value_iterator_new") {
				var array = lower.nullCheckable(arguments[0]);
				if (array != null)
					WasmFunctionLower.emit(body, lower.nullAccessCheck(array, values));
				lowerIteratorNew(lower, body, output, arguments[0], values, allocator);
				return;
			}
			if (runtimeName == "__value_iterator_array" || runtimeName == "__value_iterator_advance") {
				var iterator = arguments[0],
					iteratorLocal = WasmFunctionLower.requiredLocal(values, iterator.id),
					destination = WasmFunctionLower.requiredLocal(values,
						output.id);
				var represented = context.representation.model.valueIterator(runtimeName
					== "__value_iterator_advance",
					iterator, destination, iteratorLocal);
				if (WasmFunctionLower.emitIfHandled(body, represented))
					{} else if (runtimeName == "__value_iterator_array") {
					WasmFunctionLower.emit(body, [
						LocalGet(iteratorLocal),
						I32Load(WasmLayout.ITERATOR_ARRAY_OFFSET),
						LocalSet(destination)
					]);
				} else {
					var sequence:Array<WasmInstruction> = [
						LocalGet(iteratorLocal),
						I32Load(WasmLayout.ITERATOR_POSITION_OFFSET),
						LocalGet(iteratorLocal),
						I32Load(WasmLayout.ITERATOR_ARRAY_OFFSET),
						I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
						I32LtS,
						If(null),
						LocalGet(iteratorLocal),
						I32Load(WasmLayout.ITERATOR_POSITION_OFFSET),
						LocalSet(destination),
						LocalGet(iteratorLocal),
						LocalGet(destination),
						I32Const(1),
						I32Add,
						I32Store(WasmLayout.ITERATOR_POSITION_OFFSET),
						Else
					];
					sequence = sequence.concat(lower.trapOrThrow(IteratorExhausted, 1));
					sequence.push(End);
					WasmFunctionLower.emit(body, sequence);
				}
				return;
			}
			var outputLocal = (switch (output.type) {
				case Void:
					true;
				default:
					false;
			}) ? -1 : WasmFunctionLower.requiredLocal(values, output.id), interop = context.representation.interop,
				represented = interop == null ? UseDefault : interop.lowerRuntimeCall(runtimeName,
				output,
				arguments,
				outputLocal,
				[for (argument in arguments) WasmFunctionLower.requiredLocal(values, argument.id)]);
			if (WasmFunctionLower.emitIfHandled(body, represented)) {} else if (runtimeName == "__std_is_exact_type"
				&& arguments.length == 2
				&& outputLocal >= 0
				&& (switch lower.typeValues.get(arguments[1].id) {
					case Obj(_): true;
					default: false;
				})) {
				WasmFunctionLower.emit(body,
					context.representation.model.exactTypeTest(WasmFunctionLower.requiredLocal(values, arguments[0].id),
					WasmFunctionLower.requiredLocal(values, arguments[1].id), outputLocal));
			} else {
				var fallback =
					context.representation.model.runtimeCallFallback(runtimeName
					== compiler.ir.passes.scalars.IrScalarClosures.RECEIVER_QUERY ? name.name : runtimeName,
					output,
					arguments,
					outputLocal,
					[for (argument in arguments) WasmFunctionLower.requiredLocal(values, argument.id)]);
				if (!WasmFunctionLower.emitIfHandled(body, fallback)
					&& !lowerInt64Native(body, output, runtimeName, arguments, values)) {
					for (argument in arguments)
						body.push(LocalGet(WasmFunctionLower.requiredLocal(values, argument.id)));
					body.push(Call(context.representation.model.runtimeFunction(name.name)));
					if ((switch (output.type) {
						case Void:
							false;
						default:
							true;
					})) body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
				}
			}
		}
	}

	static function lowerIteratorNew(lower:WasmFunctionLower, body:Array<WasmInstruction>, output:IrValue,
			array:IrValue, values:Map<Int, Int>,
			allocator:Int):Void {
		var iteratorLocal = WasmFunctionLower.requiredLocal(values,
			output.id),
			represented = lower.context.representation.aggregates.iteratorNew(array,
				iteratorLocal,
				WasmFunctionLower.requiredLocal(values, array.id));
		if (WasmFunctionLower.emitIfHandled(body, represented)) {} else WasmFunctionLower.emit(body,
			[
				I32Const(WasmLayout.ITERATOR_SIZE),
				Call(allocator),
				LocalTee(iteratorLocal),
				I32Const(lower.typeId(Abstract(compiler.ir.IrTypeTools.HX_ITERATOR))),
				I32Store(0),
				LocalGet(iteratorLocal),
				I32Const(lower.typeId(output.type)),
				I32Store(WasmLayout.ITERATOR_TYPE_OFFSET),
				LocalGet(iteratorLocal),
				LocalGet(WasmFunctionLower.requiredLocal(values, array.id)),
				I32Store(WasmLayout.ITERATOR_ARRAY_OFFSET),
				LocalGet(iteratorLocal),
				I32Const(0),
				I32Store(WasmLayout.ITERATOR_POSITION_OFFSET)
			]);
	}

	static function lowerCNativeCall(lower:WasmFunctionLower, body:Array<WasmInstruction>, output:IrValue, name:String,
			arguments:Array<IrValue>,
			values:Map<Int, Int>, functions:SymbolMap<Int>):Void {
		var native:Null<IrCNative> = null;
		for (candidate in lower.context.program.cNatives) if (candidate.name == name) native = candidate;
		if (native == null)
			throw new InternalError('Wasm C native call "$name" has no declared import contract');
		var importId = SymbolTable.known(name),
			importIndex = importId.isNone() ? null : functions.get(importId);
		if (importIndex == null)
			throw new InternalError('Wasm C native call "$name" has no declared import contract');
		var pointerLengthImportIndex = -1, pointerReleaseImportIndex = -1;
		if (((switch (native.result) {
			case ManagedBytes:
				true;
			default:
				false;
		}) && native.pointerLength != null)
			|| (WasmModuleSupport.isGcNativePointerType(native.result) && native.pointerOwnership == "owned")) {
			var lengthNative:Null<IrCNative> = null;
			if ((switch (native.result) {
				case ManagedBytes:
					true;
				default:
					false;
			}) && native.pointerLength != null) {
				for (candidate in lower.context.program.cNatives) if (candidate.symbol
					== native.pointerLength) lengthNative = candidate;
				if (lengthNative != null) {
					var lengthId = SymbolTable.known(lengthNative.name),
						importedLength = lengthId.isNone() ? null : functions.get(lengthId);
					if (importedLength != null) pointerLengthImportIndex = importedLength;
				}
			}
			if (native.pointerOwnership == "owned" && native.pointerRelease
				!= null) for (candidate in lower.context.program.cNatives) if (candidate.symbol
				== native.pointerRelease) {
				var releaseId = SymbolTable.known(candidate.name),
					importedRelease = releaseId.isNone() ? null : functions.get(releaseId);
				if (importedRelease != null) pointerReleaseImportIndex = importedRelease;
			}
		}
		var outputLocal = (switch (output.type) {
			case Void:
				true;
			default:
				false;
		}) ? -1 : WasmFunctionLower.requiredLocal(values, output.id), interop = lower.context.representation.interop,
			represented = interop == null ? UseDefault : interop.lowerCNativeCall(native,
			arguments,
			outputLocal,
			[for (argument in arguments) WasmFunctionLower.requiredLocal(values, argument.id)],
			importIndex,
			pointerLengthImportIndex,
			pointerReleaseImportIndex);
		if (WasmFunctionLower.emitIfHandled(body, represented)) {} else {
			var bytesDataPointer = lower.context.representation.model.runtimeFunction("__haxeon_bytes_data_pointer");
			for (argument in arguments) nativeArgument(body, argument, values, bytesDataPointer);
			body.push(Call(importIndex));
			if ((switch (output.type) {
				case Void:
					false;
				default:
					true;
			})) body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
		}
	}

	/** Whether `symbol` is an Int64 native the Wasm backends lower inline (`lowerInt64Native`). */
	public static function isInt64Native(symbol:String):Bool
		return switch symbol {
			case "__int64_add", "__int64_and", "__int64_compare", "__int64_div", "__int64_from_float", "__int64_make",
				"__int64_mod", "__int64_mul", "__int64_neg", "__int64_of_int", "__int64_or", "__int64_shl",
				"__int64_shr", "__int64_sub", "__int64_unsigned_compare", "__int64_ushr",
				"__int64_xor": true;
			default: false;
		};

	/** `symbol`, an Int64 native, as Wasm instructions; false when it is not one. */
	static function lowerInt64Native(body:Array<WasmInstruction>,
			output:IrValue,
			symbol:String,
			arguments:Array<IrValue>,
			values:Map<Int, Int>):Bool {
		if (symbol == "__int64_of_int") {
			if (arguments.length != 1 || (switch (arguments[0].type) {
				case I32:
					false;
				default:
					true;
			}) || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError("Invalid haxe.Int64.ofInt Wasm native signature");
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[0].id)));
			body.push(I64ExtendI32S);
			body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
			return true;
		}
		if (symbol == "__int64_from_float") {
			if (arguments.length != 1 || (switch (arguments[0].type) {
				case F64:
					false;
				default:
					true;
			}) || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError("Invalid haxe.Int64.fromFloat Wasm native signature");
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[0].id)));
			body.push(I64FromF64);
			body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
			return true;
		}
		// ucompare orders the words as unsigned: only the first test differs.
		if (symbol == "__int64_compare" || symbol == "__int64_unsigned_compare") {
			if (arguments.length != 2 || (switch (output.type) {
				case I32:
					false;
				default:
					true;
			})) throw new InternalError('Invalid $symbol Wasm native signature');
			var outputLocal = WasmFunctionLower.requiredLocal(values,
				output.id),
				leftLocal = WasmFunctionLower.requiredLocal(values, arguments[0].id),
				rightLocal = WasmFunctionLower.requiredLocal(values,
					arguments[1].id);
			body.push(LocalGet(leftLocal));
			body.push(LocalGet(rightLocal));
			body.push(symbol == "__int64_compare" ? I64LtS : I64LtU);
			body.push(If(null));
			body.push(I32Const(-1));
			body.push(LocalSet(outputLocal));
			body.push(Else);
			body.push(LocalGet(leftLocal));
			body.push(LocalGet(rightLocal));
			body.push(I64Eq);
			body.push(If(null));
			body.push(I32Const(0));
			body.push(LocalSet(outputLocal));
			body.push(Else);
			body.push(I32Const(1));
			body.push(LocalSet(outputLocal));
			body.push(End);
			body.push(End);
			return true;
		}
		if (symbol == "__int64_shl" || symbol == "__int64_shr" || symbol == "__int64_ushr") {
			if (arguments.length != 2 || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError('Invalid $symbol Wasm native signature');
			var valueLocal = WasmFunctionLower.requiredLocal(values,
				arguments[0].id),
				shiftLocal = WasmFunctionLower.requiredLocal(values, arguments[1].id),
				outputLocal = WasmFunctionLower.requiredLocal(values,
					output.id);
			body.push(LocalGet(shiftLocal));
			body.push(I32Const(0));
			body.push(I32LtS);
			body.push(LocalGet(shiftLocal));
			body.push(I32Const(64));
			body.push(I32LtS);
			body.push(I32Eqz);
			body.push(I32Or);
			body.push(If(null));
			if (symbol == "__int64_shr") {
				body.push(LocalGet(valueLocal));
				body.push(I64Const(0));
				body.push(I64LtS);
				body.push(If(null));
				body.push(I64Const(-1));
				body.push(LocalSet(outputLocal));
				body.push(Else);
				body.push(I64Const(0));
				body.push(LocalSet(outputLocal));
				body.push(End);
			} else {
				body.push(I64Const(0));
				body.push(LocalSet(outputLocal));
			}
			body.push(Else);
			body.push(LocalGet(valueLocal));
			body.push(LocalGet(shiftLocal));
			body.push(I64ExtendI32U);
			body.push(symbol == "__int64_shl" ? I64Shl : symbol == "__int64_shr" ? I64ShrS : I64ShrU);
			body.push(LocalSet(outputLocal));
			body.push(End);
			return true;
		}
		var operation = switch symbol {
			case "__int64_add":
				I64Add;
			case "__int64_sub":
				I64Sub;
			case "__int64_mul":
				I64Mul;
			case "__int64_and":
				I64And;
			case "__int64_or":
				I64Or;
			case "__int64_xor":
				I64Xor;
			case _:
				null;
		};
		// Haxe's truncating division and its remainder. A zero divisor traps, Wasm's division by zero; the minimum divided by -1,
		// which i64.div_s also traps on, is negated instead (wrapping to the minimum), and its remainder is 0.
		if (symbol == "__int64_div" || symbol == "__int64_mod") {
			if (arguments.length != 2 || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError('Invalid $symbol Wasm native signature');
			var dividend = WasmFunctionLower.requiredLocal(values, arguments[0].id),
				divisor = WasmFunctionLower.requiredLocal(values, arguments[1].id),
				result = WasmFunctionLower.requiredLocal(values, output.id),
				division = symbol == "__int64_div";
			body.push(LocalGet(divisor));
			body.push(I64Const(-1));
			body.push(I64Eq);
			body.push(If(null));
			if (division) {
				body.push(I64Const(0));
				body.push(LocalGet(dividend));
				body.push(I64Sub);
			} else
				body.push(I64Const(0));
			body.push(LocalSet(result));
			body.push(Else);
			body.push(LocalGet(dividend));
			body.push(LocalGet(divisor));
			body.push(division ? I64DivS : I64RemS);
			body.push(LocalSet(result));
			body.push(End);
			return true;
		}
		if (symbol == "__int64_neg") {
			if (arguments.length != 1 || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError("Invalid haxe.Int64.neg Wasm native signature");
			body.push(I64Const(0));
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[0].id)));
			body.push(I64Sub);
			body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
			return true;
		}
		if (symbol == "__int64_make") {
			if (arguments.length != 2 || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError("Invalid haxe.Int64.make Wasm native signature");
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[0].id)));
			body.push(I64ExtendI32S);
			body.push(I64Const(32));
			body.push(I64Shl);
			body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[1].id)));
			body.push(I64ExtendI32U);
			body.push(I64Or);
			body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
			return true;
		}
		if (operation == null) return false;
		if (arguments.length != 2 || (switch (output.type) {
			case I64:
				false;
			default:
				true;
		})) throw new InternalError('Invalid $symbol Wasm native signature');
		body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[0].id)));
		body.push(LocalGet(WasmFunctionLower.requiredLocal(values, arguments[1].id)));
		body.push(operation);
		body.push(LocalSet(WasmFunctionLower.requiredLocal(values, output.id)));
		return true;
	}

	static function nativeArgument(body:Array<WasmInstruction>,
			argument:IrValue,
			values:Map<Int, Int>,
			bytesDataPointer:Int):Void {
		body.push(LocalGet(WasmFunctionLower.requiredLocal(values, argument.id)));
		switch argument.type {
			case Bytes, ManagedBytes:
				body.push(Call(bytesDataPointer));
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.HX_BYTES):
				body.push(Call(bytesDataPointer));
			case _:
		}
	}

	static function classVirtualTargets(program:IrProgram,
			staticType:String,
			methodName:String,
			functions:SymbolMap<Int>):Array<{
				typeName:String,
				functionIndex:Int,
				argumentTypes:Array<IrType>,
				resultType:IrType
			}> {
		var result:Array<{typeName:String, functionIndex:Int, argumentTypes:Array<IrType>, resultType:IrType}> = [];
		var index = IrProgramIndex.of(program);
		for (object in index.subtypesOf(staticType)) {
			var functionName = index.findMethod(object.name, methodName);
			if (functionName != null) {
				var functionId = SymbolTable.known(functionName),
					functionIndex = functionId.isNone() ? null : functions.get(functionId),
					targetFunction = index.func(functionName);
				if (functionIndex != null) {
					if (targetFunction == null)
						throw new InternalError('Wasm class target "$functionName" has no Haxe function signature');
					result.push({
						typeName: object.name,
						functionIndex: functionIndex,
						argumentTypes: [for (argument in targetFunction.arguments) argument.type],
						resultType: targetFunction.result
					});
				}
			}
		}
		result.sort((left, right) -> objectInheritanceDepth(program,
			right.typeName) - objectInheritanceDepth(program,
			left.typeName));
		return result;
	}

	static function isObjectSubtype(program:IrProgram,
			actual:String, expected:String):Bool return IrProgramIndex.of(program).isObjectSubtype(actual,
		expected);

	static function objectInheritanceDepth(program:IrProgram,
			typeName:String):Int return IrProgramIndex.of(program).inheritanceDepth(typeName);

	static function findMethod(program:IrProgram,
			objectName:String, methodName:String):Null<String> return IrProgramIndex.of(program).findMethod(objectName,
		methodName);
}

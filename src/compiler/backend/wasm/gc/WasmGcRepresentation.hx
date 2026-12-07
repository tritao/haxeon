package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmNumberBoxes;
import compiler.ir.model.IrInstructionBuilder.IrInstructions;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrBody;
import compiler.core.InternalError;
import compiler.ir.model.IrArrayNatives;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.analysis.IrReachability;
import haxe.io.Bytes as HaxeBytes;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.Ir.IrObjectField;
import compiler.ir.model.IrFunction;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.EnumStringDescriptors;
import compiler.backend.wasm.WasmDynamicCalls;
import compiler.backend.wasm.WasmRepresentation.WasmAggregateRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmCallRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmFunctionRepresentationContext;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmRepresentation.WasmValueRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmModelRepresentation;
import compiler.backend.wasm.gc.WasmGcContext;
import compiler.backend.wasm.gc.WasmGcFunctionContext;
import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.core.StdlibNames;

/** Native Wasm GC representation: engine references and declared struct/array fields. */
class WasmGcRepresentation implements WasmValueRepresentation implements WasmAggregateRepresentation implements WasmCallRepresentation implements WasmModelRepresentation {
	/** Global holding the module's static data array (see WasmGcModuleBuilder.addGcStaticData). */
	public static inline final STATIC_DATA_GLOBAL = "__haxeon_static_data";

	final gc:WasmGcContext;
	final plan:WasmGcTypePlan;
	final functionContext:Null<WasmGcFunctionContext>;

	public function new(gc:WasmGcContext, ?functionContext:WasmGcFunctionContext) {
		this.gc = gc;
		this.plan = gc.plan;
		this.functionContext = functionContext;
	}

	public function forFunction(context:WasmFunctionRepresentationContext):WasmGcRepresentation {
		var functionContext = new WasmGcFunctionContext(gc, context.body, context.exceptionTag,
			context.allocateLocal);
		return forFunctionContext(functionContext);
	}

	public function forFunctionContext(context:WasmGcFunctionContext):WasmGcRepresentation
		return new WasmGcRepresentation(gc, context);

	function allocateLocal(type:WasmValueType):Int {
		return functionState().allocateLocal(type);
	}

	function functionState():WasmGcFunctionContext {
		if (functionContext == null)
			throw new InternalError("Wasm GC operation requires a function representation context");
		return functionContext;
	}

	function nativePointerRaw(pointerLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(pointerLocal),
			RefIsNull,
			If(I32),
			I32Const(0),
			Else,
			LocalGet(pointerLocal),
			StructGet(plan.nativePointerTypeIndex, 0),
			End
		];

	public function valueType(type:IrType):WasmValueType
		return plan.valueType(type);

	public function zeroValue(type:IrType):Array<WasmInstruction>
		return switch valueType(type) {
			case I32: [I32Const(0)];
			case I64: [I64Const(0)];
			case F32: [F32Const(0)];
			case F64: [F64Const(0)];
			case Ref(ref): [RefNull(ref.heap)];
		};

	static function isNativeCallbackType(type:IrType):Bool
		return switch type {
			case Abstract("native_callback"): true;
			case _: false;
		};

	public function nullValue(type:IrType, destination:Int):Array<WasmInstruction>
		return switch valueType(type) {
			case Ref(ref): [RefNull(ref.heap), LocalSet(destination)];
			case I32 if ((switch (type) {
				case RawPtr: true;
				default: false;
			}) || isNativeCallbackType(type)): [I32Const(0), LocalSet(destination)];
			default: throw new InternalError('Wasm GC null value requires a reference type, got $type');
		};

	public function constantString(value:String, destination:Int, strings:Map<String, Int>):WasmLoweringResult {
		if (value == "Reached compiler-generated unreachable block")
			return [Unreachable];
		return stringLiteral(value, destination);
	}

	// Allocate each immutable literal once, lazily, so repeated evaluations reuse its rooted value.
	function stringLiteral(value:String, destination:Int):Array<WasmInstruction> {
		var length = HaxeBytes.ofString(value).length,
			global = gc.stringGlobal(value);
		return [
			GlobalGet(global),
			LocalTee(destination),
			RefIsNull,
			If(null),
			I32Const(0),
			I32Const(length),
			ArrayNewData(plan.byteArrayTypeIndex, gc.stringSegment(value)),
			I32Const(0),
			I32Const(length),
			I32Const(value.length),
			StructNew(plan.bytesTypeIndex),
			LocalTee(destination),
			GlobalSet(global),
			End
		];
	}

	public function newObject(typeName:String, destination:Int):Array<WasmInstruction> {
		var typeIndex = plan.objectType(typeName),
			body:Array<WasmInstruction> = [
				StructNewDefault(plan.objectType(typeName)),
				LocalSet(destination),
				LocalGet(destination),
				I32Const(plan.runtimeTypeIds.id(Obj(typeName))),
				StructSet(typeIndex, 0)
			];
		var declaration:Null<compiler.ir.model.Ir.IrObject> = null;
		for (object in plan.program.objects)
			if (object.name == typeName)
				declaration = object;
		if (declaration != null) {
			var nativeLayout = declaration.nativeLayout;
			if (nativeLayout != null && plan.usesBytePayload(typeName))
				body = body.concat([
					LocalGet(destination),
					I32Const(nativeLayout.size),
					ArrayNewDefault(plan.byteArrayTypeIndex),
					StructSet(typeIndex, 1),
					LocalGet(destination),
					I32Const(0),
					StructSet(typeIndex, 2)
				]);
		}
		return body;
	}

	public function fieldGet(object:IrValue, fieldName:String, destination:Int,
			objectLocal:Int):Array<WasmInstruction> {
		if (StringTools.startsWith(fieldName, WasmScalarAbi.RESULT_FIELD_PREFIX)) {
			var index = Std.parseInt(fieldName.substr(WasmScalarAbi.RESULT_FIELD_PREFIX.length)),
				results = functionState().scalarResults.get(object.id);
			if (index == null || results == null || index < 0 || index >= results.length)
				throw new InternalError('Missing scalar Wasm GC call result $fieldName');
			return [LocalGet(results[index]), LocalSet(destination)];
		}
		var objectName = requireObjectName(object.type),
			typeIndex = plan.objectType(objectName);
		if (fieldName == compiler.ir.names.IrReceiverCheck.CHECK_FIELD)
			return [LocalGet(objectLocal), StructGet(typeIndex, 0), Drop];
		var field:IrObjectField = plan.objectField(objectName, fieldName);
		if (plan.usesBytePayload(objectName) && field.nativeLayout != null)
			return field.nativeLayout.inlineRecord ? inlineRecordGet(field, destination, objectName,
				objectLocal) : nativeFieldGet(field, destination, objectName, objectLocal);
		var fieldIndex = plan.objectFieldIndex(objectName, fieldName);
		return [LocalGet(objectLocal), StructGet(typeIndex, fieldIndex), LocalSet(destination)];
	}

	public function nullTest(type:IrType):WasmInstruction
		return switch type {
			case EnumTag(_): I32Eqz;
			default: RefIsNull;
		};

	/** Identity compares `eqref`s, which also traps on host values that have no identity. */
	public function exactTypeTest(valueLocal:Int, typeLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var root = plan.objectRootTypeIndex;
		// Without objects, nothing is one.
		if (root < 0)
			return [I32Const(0), LocalSet(outputLocal)];
		return [
			I32Const(0),
			LocalSet(outputLocal),
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(root)}),
			If(null),
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(root)}),
			StructGet(root, 0),
			LocalGet(typeLocal),
			I32Eq,
			LocalSet(outputLocal),
			End
		];
	}

	public function objectClassId(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var root = plan.objectRootTypeIndex;
		if (root < 0)
			return [I32Const(-1), LocalSet(outputLocal)];
		return [
			I32Const(-1),
			LocalSet(outputLocal),
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(root)}),
			If(null),
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(root)}),
			StructGet(root, 0),
			I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
			I32Sub,
			LocalTee(outputLocal),
			I32Const(plan.runtimeTypeIds.classHashes.length),
			I32LtU,
			I32Eqz,
			If(null),
			I32Const(-1),
			LocalSet(outputLocal),
			End,
			End
		];
	}

	public function referenceIdentity(argumentLocals:Array<Int>, outputLocal:Int):Array<WasmInstruction> {
		var result:Array<WasmInstruction> = [];
		for (local in argumentLocals) {
			result.push(LocalGet(local));
			result.push(RefCast({nullable: true, heap: Eq}));
		}
		result.push(RefEq);
		result.push(LocalSet(outputLocal));
		return result;
	}

	/** Dynamic equality requires eqref, including its trap for unsupported host values. */
	public function nullEquality(otherLocal:Int, outputLocal:Int):Null<Array<WasmInstruction>>
		return [
			LocalGet(otherLocal),
			RefCast({nullable: true, heap: Eq}),
			RefIsNull,
			LocalSet(outputLocal)
		];

	public function referenceLane(type:IrType, unpack:Bool):Array<WasmInstruction>
		return switch valueType(type) {
			case Ref(reference):
				if (unpack) switch reference.heap {
					case Any: [];
					default: [RefCast(reference)];
				} else [];
			default:
				throw new InternalError('A scalar value cannot occupy a Wasm GC reference lane: $type');
		};

	/** The engine traces references; scalar places need no root locals. */
	public function scalarReferenceLocals():Map<Int, Array<Int>>
		return [];

	public function pendingExceptionReturn(ir:IrBody, locals:Map<Int, Int>, exception:Int,
			takeException:Array<WasmInstruction>):Null<Array<WasmInstruction>>
		return null;

	public function staticClosureDescriptor(name:String, type:IrType):Null<Int>
		return null;

	public function closureCastName(type:IrType):Null<String>
		return null;

	public function closureSignatureId(type:IrType):Null<Int>
		return null;

	public function valueIterator(advance:Bool, iterator:IrValue, destination:Int, iteratorLocal:Int):WasmLoweringResult
		return advance ? valueIteratorAdvance(iterator, destination, iteratorLocal) : valueIteratorArray(iterator,
			destination, iteratorLocal);

	/** The runtime calls the interop representation leaves to shared lowering go through this representation's own. */
	public function runtimeCallFallback(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult
		return lowerRuntimeCall(name, output, arguments, outputLocal, argumentLocals);

	public function runtimeFunction(name:String):Int
		return WasmModuleSupport.requiredFunctionIndex(gc.functions, name);

	public function hasScalarCall(name:String):Bool
		return plan.scalarSignatures.exists(name);

	public function hasScalarClosure(type:IrType):Bool
		return plan.scalarClosures.exists(IrTypeIdentity.text(type));

	public function hasScalarVirtual(receiver:IrType, method:String):Bool
		return plan.scalarVirtuals.exists(WasmScalarAbi.virtualKey(receiver, method));

	/** Turn an uncaught method exception into receiver state plus the original exception. */
	public function scalarExceptionWrapper(ir:IrBody, body:Array<WasmInstruction>, locals:Map<Int, Int>,
			tag:Null<Int>, cleanup:Array<WasmInstruction>):Null<Array<WasmInstruction>> {
		var signature = plan.scalarSignatures.get(ir.name);
		if (signature == null || !signature.throwsReceiver)
			return null;
		if (tag == null)
			throw new InternalError('Scalar method "${ir.name}" has no exception tag');
		var receiver:Null<IrValue> = scalarReceiver(ir, signature.receiverId);
		if (receiver == null)
			throw new InternalError('Scalar method "${ir.name}" has no receiver state');
		var candidate = functionState().scalarLocals.get(receiver),
			fields = plan.physicalFields(requireObjectName(receiver.type)),
			exception = allocateLocal(valueType(Dyn)),
			result:Array<WasmInstruction> = [Try(null)];
		for (instruction in body)
			result.push(instruction);
		result.push(Catch(tag));
		result.push(LocalSet(exception));
		for (field in fields) {
			if (candidate == null) {
				result.push(LocalGet(scalarValueLocal(locals, receiver.id)));
				result.push(StructGet(plan.objectType(requireObjectName(receiver.type)),
					plan.objectFieldIndex(requireObjectName(receiver.type), field.name)));
			} else
				result.push(LocalGet(scalarFieldLocal(candidate, field.name)));
		}
		if ((switch (signature.result) {
			case Void: false;
			default: true;
		})) {
			if (plan.values.isValue(signature.result))
				for (slot in plan.values.leaves(signature.result))
					for (instruction in zeroValue(slot.type))
						result.push(instruction);
			else
				for (instruction in zeroValue(signature.result))
					result.push(instruction);
		}
		result.push(LocalGet(exception));
		result.push(I32Const(1));
		result.push(Return);
		result.push(End);
		result.push(Unreachable);
		return result;
	}

	public function scalarCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>,
			functionIndex:Int):Array<WasmInstruction> {
		var signature = plan.scalarSignatures.get(name);
		if (signature == null)
			throw new InternalError('Unknown scalar Wasm GC call "$name"');
		var body:Array<WasmInstruction> = [for (local in argumentLocals) LocalGet(local)];
		body.push(Call(functionIndex));
		if (signature.mutatesReceiver || plan.values.isValue(signature.result)) {
			var locals:Array<Int> = [for (type in plan.scalarResultTypes(signature)) allocateLocal(type)];
			var index = locals.length - 1;
			while (index >= 0) {
				body.push(LocalSet(locals[index]));
				index--;
			}
			functionState().scalarResults.set(output.id, locals);
		} else if ((switch (output.type) {
			case Void: false;
			default: true;
		}))
			body.push(LocalSet(outputLocal));
		return body;
	}

	public function scalarClosureCall(type:IrType, staticType:Int, instanceType:Int, closureLocal:Int, output:IrValue,
			outputLocal:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		var resultType = switch type {
			case Function(_, result): result;
			default: throw new InternalError("Invalid scalar closure type");
		}, resultLocals:Array<Int> = [];
		if (plan.values.isValue(resultType)) {
			for (part in plan.scalarValueTypes(resultType))
				resultLocals.push(allocateLocal(part));
			functionState().scalarResults.set(output.id, resultLocals);
		} else if ((switch (resultType) {
			case Void: false;
			default: true;
		}))
			resultLocals.push(outputLocal);
		var body:Array<WasmInstruction> = [
			LocalGet(closureLocal),
			StructGet(plan.closureTypeIndex, 0),
			I32Const(1),
			I32And,
			If(null)
		];
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body = body.concat([
			LocalGet(closureLocal),
			StructGet(plan.closureTypeIndex, 0),
			I32Const(1),
			I32ShrU,
			CallIndirect(staticType)
		]);
		var index = resultLocals.length - 1;
		while (index >= 0) {
			body.push(LocalSet(resultLocals[index]));
			index--;
		}
		body = body.concat([Else, LocalGet(closureLocal), StructGet(plan.closureTypeIndex, 1)]);
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body = body.concat([
			LocalGet(closureLocal),
			StructGet(plan.closureTypeIndex, 0),
			I32Const(1),
			I32ShrU,
			CallIndirect(instanceType)
		]);
		index = resultLocals.length - 1;
		while (index >= 0) {
			body.push(LocalSet(resultLocals[index]));
			index--;
		}
		body.push(End);
		return body;
	}

	public function scalarVirtualCall(receiver:IrValue, method:String, receiverLocal:Int, output:IrValue,
			outputLocal:Int, arguments:Array<IrValue>,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		var virtual = plan.scalarVirtuals.get(WasmScalarAbi.virtualKey(receiver.type, method));
		if (virtual == null)
			throw new InternalError('Missing scalar virtual method "$method"');
		var resultLocals:Array<Int> = [];
		if (plan.values.isValue(virtual.signature.result)) {
			for (part in plan.scalarValueTypes(virtual.signature.result))
				resultLocals.push(allocateLocal(part));
			functionState().scalarResults.set(output.id, resultLocals);
		} else if ((switch (virtual.signature.result) {
			case Void: false;
			default: true;
		}))
			resultLocals.push(outputLocal);
		var body:Array<WasmInstruction> = [];
		for (index in 0...virtual.targets.length) {
			var target = virtual.targets[index],
				type = plan.objectType(target.typeName),
				functionIndex = gc.functions.get(target.clone);
			if (functionIndex == null)
				throw new InternalError('Missing scalar virtual target "${target.clone}"');
			body = body.concat([
				LocalGet(receiverLocal),
				RefTest({nullable: false, heap: Type(type)}),
				If(null),
				LocalGet(receiverLocal),
				RefCast({nullable: false, heap: Type(type)})
			]);
			var argumentIndex = 0;
			for (argument in virtual.signature.arguments) {
				if (plan.values.isValue(argument)) {
					for (_ in plan.scalarValueTypes(argument))
						body.push(LocalGet(argumentLocals[argumentIndex++]));
				} else {
					body = body.concat(virtualArgument(arguments[argumentIndex], argument,
						argumentLocals[argumentIndex]));
					argumentIndex++;
				}
			}
			body.push(Call(functionIndex));
			var resultIndex = resultLocals.length - 1;
			while (resultIndex >= 0) {
				body.push(LocalSet(resultLocals[resultIndex]));
				resultIndex--;
			}
			body = body.concat(index < virtual.targets.length - 1 ? [Else] : [Else, Unreachable]);
		}
		for (_ in virtual.targets)
			body.push(End);
		return body;
	}

	public function fieldSet(object:IrValue, fieldName:String, objectLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var objectName = requireObjectName(object.type),
			typeIndex = plan.objectType(objectName),
			field:IrObjectField = plan.objectField(objectName, fieldName);
		if (plan.usesBytePayload(objectName) && field.nativeLayout != null)
			return field.nativeLayout.inlineRecord ? inlineRecordSet(field, objectName, objectLocal,
				valueLocal) : nativeFieldSet(field, objectName, objectLocal, valueLocal);
		var fieldIndex = plan.objectFieldIndex(objectName, fieldName);
		var body:Array<WasmInstruction> = [LocalGet(objectLocal), LocalGet(valueLocal)];
		appendFieldNarrowing(body, field);
		body.push(StructSet(typeIndex, fieldIndex));
		return body;
	}

	static function appendFieldNarrowing(body:Array<WasmInstruction>, field:IrObjectField):Void {
		var native = compiler.ir.model.IrFieldStorage.scalar(field.type, field.nativeLayout),
			held = IrTypeTools.valueType(field.type);
		if (held.match(F32))
			return; // A Float32 is already at its storage width.
		if (native != null) {
			var bits = switch held {
				case I32: 32;
				case I64: 64;
				default: 0;
			};
			if (bits > 0 && native.size > 0 && native.size * 8 < bits) {
				var shift = bits - native.size * 8;
				body.push(bits == 64 ? I64Const(shift) : I32Const(shift));
				body.push(bits == 64 ? I64Shl : I32Shl);
				body.push(bits == 64 ? I64Const(shift) : I32Const(shift));
				body.push(bits == 64 ? (native.signed ? I64ShrS : I64ShrU) : (native.signed ? I32ShrS : I32ShrU));
			}
		}
	}

	/** Use mutable scalar locals for nonescaping value places even across handler edges. */
	public function scalarLocal(ir:IrBody, row:Int, locals:Map<Int, Int>):Null<Array<WasmInstruction>> {
		return switch ir.opcode(row) {
			case IrOpcode.ValueInit:
				var out = ir.value(ir.output(row));
				var candidate = functionState().scalarLocals.get(out);
				if (candidate == null) null;
				else {
					var body:Array<WasmInstruction> = [];
					for (field in candidate.declarations) {
						for (instruction in zeroValue(field.type))
							body.push(instruction);
						body.push(LocalSet(scalarFieldLocal(candidate, field.name)));
					}
					body;
				}
			case IrOpcode.FieldGet:
				var out = ir.value(ir.output(row)), owner = ir.value(ir.operand(row, 0)), name = ir.symbol(row).name;
				var candidate = functionState().scalarLocals.get(owner);
				if (candidate == null) null;
				else if (name == compiler.ir.names.IrReceiverCheck.CHECK_FIELD)[];
				else [
					LocalGet(scalarFieldLocal(candidate, name)),
					LocalSet(scalarValueLocal(locals, out.id))
				];
			case IrOpcode.FieldSet:
				var owner = ir.value(ir.operand(row, 0)),
					name = ir.symbol(row).name,
					value = ir.value(ir.operand(row, 1));
				var candidate = functionState().scalarLocals.get(owner);
				if (candidate == null) null;
				else {
					var body:Array<WasmInstruction> = [LocalGet(scalarValueLocal(locals, value.id))];
					appendFieldNarrowing(body, plan.objectField(candidate.typeName, name));
					body.push(LocalSet(scalarFieldLocal(candidate, name)));
					body;
				}
			default: null;
		};
	}

	static function scalarFieldLocal(candidate:compiler.backend.wasm.WasmScalarLocals.WasmScalarLocal,
			name:String):Int {
		var local = candidate.fields.get(name);
		if (local == null)
			throw new InternalError('Missing scalar Wasm GC field "$name"');
		return local;
	}

	static function scalarValueLocal(locals:Map<Int, Int>, id:Int):Int {
		var local = locals.get(id);
		if (local == null)
			throw new InternalError('Missing scalar Wasm GC value $id');
		return local;
	}

	function nativeFieldGet(field:IrObjectField, destination:Int, objectName:String,
			objectLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Flat Wasm GC field "${field.name}" is missing layout metadata');
		var data = allocateLocal(Ref({nullable: true, heap: Type(plan.byteArrayTypeIndex)})),
			offset = allocateLocal(I32),
			body:Array<WasmInstruction> = objectPayloadLocation(objectName, objectLocal, native.offset, data, offset);
		var load:Array<WasmInstruction>;
		if ((switch (IrTypeTools.valueType(field.type)) {
			case I32, EnumTag(_): true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case Bool: true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case RawPtr: true;
			default: false;
		})) {
			if (native.size == 1 || native.size == 2 || native.size == 4)
				load = loadBytesI32(data, offset, native.size, native.signed);
			else
				throw new InternalError('Unsupported flat Wasm GC field storage ${native.size} bytes for ${Std.string(field.type)}');
		} else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		})) {
			if (native.size == 4)
				load = loadBytesI32(data, offset, 4,
					native.signed).concat([native.signed ? I64ExtendI32S : I64ExtendI32U]);
			else if (native.size == 8)
				load = loadBytesI64(data, offset, 8, false);
			else
				throw new InternalError('Unsupported flat Wasm GC field storage ${native.size} bytes for ${Std.string(field.type)}');
		} else if ((switch (IrTypeTools.valueType(field.type)) {
			case F32: true;
			default: false;
		}) && native.size == 4)
			load = loadBytesI32(data, offset, 4, false).concat([F32ReinterpretI32]);
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case F64: true;
			default: false;
		}) && native.size == 8)
			load = loadBytesI64(data, offset, 8, false).concat([F64ReinterpretI64]);
		else
			throw new InternalError('Unsupported flat Wasm GC field storage ${native.size} bytes for ${Std.string(field.type)}');
		body = body.concat(load);
		body.push(LocalSet(destination));
		return body;
	}

	function nativeFieldSet(field:IrObjectField, objectName:String, objectLocal:Int,
			valueLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Flat Wasm GC field "${field.name}" is missing layout metadata');
		var isWide = native.size == 8,
			bits = allocateLocal(isWide ? I64 : I32),
			data = allocateLocal(Ref({
				nullable: true,
				heap: Type(plan.byteArrayTypeIndex)
			})),
			baseOffset = allocateLocal(I32),
			body:Array<WasmInstruction> = [];
		if ((switch (IrTypeTools.valueType(field.type)) {
			case F32: true;
			default: false;
		}) && native.size == 4)
			body = [LocalGet(valueLocal), I32ReinterpretF32, LocalSet(bits)];
		else if (IrTypeTools.valueType(field.type).match(F64) && native.size == 8)
			body = [LocalGet(valueLocal), I64ReinterpretF64, LocalSet(bits)];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		}) && native.size == 4)
			body = [LocalGet(valueLocal), I32WrapI64, LocalSet(bits)];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		}) && native.size == 8)
			body = [LocalGet(valueLocal), LocalSet(bits)];
		else if (((switch (IrTypeTools.valueType(field.type)) {
			case I32, EnumTag(_): true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case Bool: true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case RawPtr: true;
			default: false;
		})) && (native.size == 1 || native.size == 2 || native.size == 4))
			body = [LocalGet(valueLocal), LocalSet(bits)];
		else
			throw new InternalError('Unsupported flat Wasm GC field storage ${native.size} bytes for ${Std.string(field.type)}');
		body = body.concat(objectPayloadLocation(objectName, objectLocal, native.offset, data, baseOffset));
		for (byteIndex in 0...native.size) {
			body.push(LocalGet(data));
			body.push(LocalGet(baseOffset));
			if (byteIndex > 0) {
				body.push(I32Const(byteIndex));
				body.push(I32Add);
			}
			body.push(LocalGet(bits));
			if (byteIndex > 0) {
				body.push(isWide ? I64Const(byteIndex * 8) : I32Const(byteIndex * 8));
				body.push(isWide ? I64ShrU : I32ShrU);
			}
			if (isWide)
				body.push(I32WrapI64);
			body.push(ArraySet(plan.byteArrayTypeIndex));
		}
		return body;
	}

	function inlineRecordGet(field:IrObjectField, destination:Int, objectName:String,
			objectLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Inline flat Wasm GC field "${field.name}" is missing layout metadata');
		var childName = switch field.type {
			case Obj(name): name;
			case _: throw new InternalError('Inline flat Wasm GC field "${field.name}" is not a source struct');
		}, childType = plan.objectType(childName);
		return [
			StructNewDefault(childType),
			LocalSet(destination),
			LocalGet(destination),
			I32Const(plan.runtimeTypeIds.id(Obj(childName))),
			StructSet(childType, 0),
			LocalGet(destination),
			LocalGet(objectLocal),
			StructGet(plan.objectType(objectName), 1),
			StructSet(childType, 1),
			LocalGet(destination),
			LocalGet(objectLocal),
			StructGet(plan.objectType(objectName), 2),
			I32Const(native.offset),
			I32Add,
			StructSet(childType, 2)
		];
	}

	function inlineRecordSet(field:IrObjectField, objectName:String, objectLocal:Int,
			valueLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Inline flat Wasm GC field "${field.name}" is missing layout metadata');
		var childName = switch field.type {
			case Obj(name): name;
			case _: throw new InternalError('Inline flat Wasm GC field "${field.name}" is not a source struct');
		}, parentData = allocateLocal(Ref({nullable: true, heap: Type(plan.byteArrayTypeIndex)})),
			childData = allocateLocal(Ref({
				nullable: true,
				heap: Type(plan.byteArrayTypeIndex)
			})), parentOffset = allocateLocal(I32), childOffset = allocateLocal(I32), body:Array<WasmInstruction> = [];
		body = body.concat(objectPayloadLocation(objectName, objectLocal, native.offset, parentData, parentOffset));
		body = body.concat(objectPayloadLocation(childName, valueLocal, 0, childData, childOffset));
		for (byteIndex in 0...native.size)
			body = body.concat([
				LocalGet(parentData),
				LocalGet(parentOffset),
				I32Const(byteIndex),
				I32Add,
				LocalGet(childData),
				LocalGet(childOffset),
				I32Const(byteIndex),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				ArraySet(plan.byteArrayTypeIndex)
			]);
		return body;
	}

	function objectPayloadLocation(objectName:String, objectLocal:Int, fieldOffset:Int, data:Int,
			offset:Int):Array<WasmInstruction> {
		return [
			LocalGet(objectLocal),
			StructGet(plan.objectType(objectName), 1),
			LocalSet(data),
			LocalGet(objectLocal),
			StructGet(plan.objectType(objectName), 2),
			I32Const(fieldOffset),
			I32Add,
			LocalSet(offset)
		];
	}

	function loadBytesI32(data:Int, offset:Int, size:Int, signed:Bool):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(data), LocalGet(offset), ArrayGetUnsigned(plan.byteArrayTypeIndex)];
		for (byte in 1...size)
			body = body.concat([
				LocalGet(data),
				LocalGet(offset),
				I32Const(byte),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I32Const(byte * 8),
				I32Shl,
				I32Or
			]);
		if (signed && size < 4) {
			var shift = 32 - size * 8;
			body = body.concat([I32Const(shift), I32Shl, I32Const(shift), I32ShrS]);
		}
		return body;
	}

	function loadBytesI64(data:Int, offset:Int, size:Int, signed:Bool):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [
			LocalGet(data),
			LocalGet(offset),
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			I64ExtendI32U
		];
		for (byte in 1...size)
			body = body.concat([
				LocalGet(data),
				LocalGet(offset),
				I32Const(byte),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I64ExtendI32U,
				I64Const(byte * 8),
				I64Shl,
				I64Or
			]);
		if (signed && size < 8) {
			var shift = 64 - size * 8;
			body = body.concat([I64Const(shift), I64Shl, I64Const(shift), I64ShrS]);
		}
		return body;
	}

	/**
	 * `value` as a Dynamic. A sized number (an array element's type, held in its compute type) boxes at its width, in its
	 * family's layout (WasmNumberBoxes): a UInt32's value zero-extended, a Float32's widened.
	 */
	public function toDynamic(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult {
		switch value.type {
			case EnumTag(name):
				return [
					LocalGet(valueLocal),
					Call(WasmModuleSupport.requiredFunctionIndex(gc.functions, gc.enumTagAdapter(name, true))),
					LocalSet(destination)
				];
			default:
		}
		var boxed = switch value.type {
			case I32, Bool, I64, F32, F64, I8, U8, I16, U16, U32, U64, TypeRef, RawPtr,
				Abstract("native_callback"): plan.boxedPrimitiveType(value.type);
			default: null;
		};
		if (boxed == null)
			return switch value.type {
				// The pointer address stays inside the managed NativePointer wrapper. Dynamic retains
				// that wrapper; SafeCast still refuses to recover a native pointer from Dynamic.
				case Abstract("native_pointer"):
					[LocalGet(valueLocal), LocalSet(destination)];
				case Obj(_), Enum(_), Array(_), Iterator(_), Function(_, _), Bytes, ManagedBytes, Dyn, Abstract(_),
					Virtual(_):
					[LocalGet(valueLocal), LocalSet(destination)];
				default:
					throw new InternalError('Wasm GC cannot convert $value.type to Dynamic yet');
			};
		return switch value.type {
			case RawPtr, TypeRef, Abstract("native_callback"):
				[
					LocalGet(valueLocal),
					I32Eqz,
					If(null),
					RefNull(Any),
					LocalSet(destination),
					Else,
					LocalGet(valueLocal),
					StructNew(boxed),
					LocalSet(destination),
					End
				];
			case F32: [LocalGet(valueLocal), F64PromoteF32, StructNew(boxed), LocalSet(destination)];
			case U32: [LocalGet(valueLocal), I64ExtendI32U, StructNew(boxed), LocalSet(destination)];
			default: [LocalGet(valueLocal), StructNew(boxed), LocalSet(destination)];
		};
	}

	public function safeCast(output:IrValue, value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult {
		switch output.type {
			case EnumTag(name):
				if (compiler.ir.verify.IrVerifier.sameType(output.type, value.type))
					return [LocalGet(valueLocal), LocalSet(destination)];
				return [
					LocalGet(valueLocal),
					Call(WasmModuleSupport.requiredFunctionIndex(gc.functions, gc.enumTagAdapter(name, false))),
					LocalSet(destination)
				];
			default:
		}
		var boxType = switch output.type {
			case I32, Bool, I64, F32, F64, TypeRef, RawPtr, Abstract("native_callback") if ((switch (value.type) {
				case Dyn: true;
				default: false;
			})): plan.boxedPrimitiveType(output.type);
			default: null;
		};
		// Any boxed number converts to Int, Int64 or Float, as on HashLink: JSON gives an Int box for a whole number.
		if (boxType != null && (switch (output.type) {
			case I32: true;
			default: false;
		}))
			return dynamicNumber(valueLocal, destination, I32);
		if (boxType != null && output.type.match(F64 | I64))
			return dynamicNumber(valueLocal, destination, output.type);
		if (boxType != null && output.type.match(F32)) {
			// Any boxed number, rounded to Float32.
			var wide = allocateLocal(F64);
			return dynamicNumber(valueLocal, wide, F64).concat([LocalGet(wide), F32DemoteF64, LocalSet(destination)]);
		}
		if (boxType != null) {
			var unbox:Array<WasmInstruction> = [
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(boxType)}),
				StructGet(boxType, 0),
				LocalSet(destination)
			];
			return switch output.type {
				case RawPtr, TypeRef, Abstract("native_callback"):
					[
						LocalGet(valueLocal),
						RefIsNull,
						If(null),
						I32Const(0),
						LocalSet(destination),
						Else,
						LocalGet(valueLocal),
						RefTest({nullable: false, heap: Type(boxType)}),
						I32Eqz,
						If(null)
					].concat(trapInstructions()).concat([End]).concat(unbox).concat([End]);
				default: unbox;
			};
		}
		var closureCast = switch output.type {
			case Function(_, _): gc.functions
				.get(WasmGcClosureAdapters.castName(WasmGcClosureAdapters.signatureId(plan, output.type)));
			default: null;
		};
		if (closureCast != null)
			// A closure created with another signature is wrapped so calls at this type reach it (WasmGcClosureAdapters).
			return [
				LocalGet(valueLocal),
				RefCast({nullable: true, heap: Type(plan.closureTypeIndex)}),
				LocalTee(destination),
				RefIsNull,
				I32Eqz,
				If(null),
				LocalGet(destination),
				Call(closureCast),
				LocalSet(destination),
				End
			];
		return switch output.type {
			case Abstract("native_pointer") if ((switch (value.type) {
				case Dyn: true;
				default: false;
			})):
			// Dynamic stores the managed wrapper, not its raw address. RefCast checks that the
			// value is a native-pointer wrapper before a typed HXI call can use it.
			[
				LocalGet(valueLocal),
				RefCast({nullable: true, heap: Type(plan.nativePointerTypeIndex)}),
				LocalSet(destination)
			];
			case Obj(_), Enum(_), Array(_), Iterator(_), Function(_, _), Bytes, ManagedBytes:
				var target = switch plan.valueType(output.type) {
					case Ref(reference): reference;
					default: throw new InternalError('Expected a Wasm GC reference type for $output.type');
				};
				[LocalGet(valueLocal), RefCast(target), LocalSet(destination)];
			case Virtual(interfaceName):
				var implementors = plan.interfaceImplementors(interfaceName),
					instructions:Array<WasmInstruction> = [
						LocalGet(valueLocal), RefIsNull, If(null),
						LocalGet(valueLocal), LocalSet(destination), Else
					];
				if (implementors.length == 0)
					instructions.push(Unreachable);
				for (index in 0...implementors.length) {
					var objectType = implementors[index];
					instructions = instructions.concat([
						LocalGet(valueLocal),
						RefTest({nullable: false, heap: Type(objectType)}),
						If(null),
						LocalGet(valueLocal),
						LocalSet(destination),
						Else
					]);
					if (index == implementors.length - 1)
						instructions.push(Unreachable);
				}
				for (_ in implementors)
					instructions.push(End);
				instructions.push(End);
				instructions;
			case Abstract(_) if ((switch (value.type) {
				case Dyn: true;
				default: false;
			})):
			// Abstracts with a concrete GC layout (maps, byte streams) narrow from anyref.
			switch plan.valueType(output.type) {
				case Ref(reference) if ((switch (reference.heap) {
					case Any: false;
					default: true;
				})): [LocalGet(valueLocal), RefCast(reference), LocalSet(destination)];
				default: [LocalGet(valueLocal), LocalSet(destination)];
			}
			case Dyn, Abstract(_):
				[LocalGet(valueLocal), LocalSet(destination)];
			case _ if (compiler.ir.verify.IrVerifier.sameType(output.type, value.type)):
				[LocalGet(valueLocal), LocalSet(destination)];
			default:
				throw new InternalError('Wasm GC cannot cast ${Std.string(value.type)} to ${Std.string(output.type)} yet');
		};
	}

	public function toVirtual(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult
		return switch value.type {
			case Abstract("native_pointer"): throw new InternalError("Wasm GC cannot cast a borrowed native pointer to a virtual interface");
			case Obj(_), Enum(_), Array(_), Iterator(_), Function(_, _), Bytes, ManagedBytes, Dyn, Abstract(_),
				Virtual(_):
				[LocalGet(valueLocal), LocalSet(destination)];
			default:
				throw new InternalError('Wasm GC cannot convert $value.type to a virtual interface yet');
		};

	public function classId(value:IrValue, destination:Int, valueLocal:Int):Array<WasmInstruction> {
		var root = plan.objectRootTypeIndex;
		if (root < 0)
			throw new InternalError("Wasm GC ClassId needs the object root type");
		return [
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(root)}),
			StructGet(root, 0),
			I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
			I32Sub,
			LocalSet(destination)
		];
	}

	public function exactCast(output:IrValue, destination:Int, valueLocal:Int):Array<WasmInstruction>
		return switch valueType(output.type) {
			case Ref(reference): [LocalGet(valueLocal), RefCast(reference), LocalSet(destination)];
			case other: throw new InternalError('Wasm GC ExactCast to ${Std.string(output.type)} is not a reference: $other');
		};

	public function equal(output:Int, left:IrValue, right:IrValue, leftLocal:Int,
			rightLocal:Int):Array<WasmInstruction> {
		return switch left.type {
			case Obj(_), Enum(_), Array(_), Iterator(_), Function(_, _), Bytes, ManagedBytes:
				[LocalGet(leftLocal), LocalGet(rightLocal), RefEq, LocalSet(output)];
			case I64:
				[LocalGet(leftLocal), LocalGet(rightLocal), I64Eq, LocalSet(output)];
			case F32:
				[LocalGet(leftLocal), LocalGet(rightLocal), F32Eq, LocalSet(output)];
			case F64:
				[LocalGet(leftLocal), LocalGet(rightLocal), F64Eq, LocalSet(output)];
			case Abstract("native_pointer"):
				nativePointerRaw(leftLocal).concat(nativePointerRaw(rightLocal)).concat([I32Eq, LocalSet(output)]);
			case I32, EnumTag(_), Bool, TypeRef, RawPtr, Abstract("native_callback"):
				[LocalGet(leftLocal), LocalGet(rightLocal), I32Eq, LocalSet(output)];
			case Dyn, Nullable(_), Abstract(_), Virtual(_):
				[
					LocalGet(leftLocal), RefCast({nullable: true, heap: Eq}),
					LocalGet(rightLocal), RefCast({
						nullable: true,
						heap: Eq
					}),
					RefEq, LocalSet(output)
				];
			case Void:
				throw new InternalError("Wasm GC cannot compare void values");
			case I8, U8, I16, U16, U32, U64:
				throw new InternalError("An integer storage type is only an array element");
		};
	}

	public function dynamicEqual(output:Int, leftLocal:Int, rightLocal:Int):WasmLoweringResult {
		var instructions:Array<WasmInstruction> = [I32Const(0), LocalSet(output)];
		var boxedTypes:Array<IrType> = [Bool, RawPtr, TypeRef, Abstract("native_callback")];
		for (type in boxedTypes) {
			var box = plan.boxedPrimitiveType(type), comparison = I32Eq;
			instructions = instructions.concat([
				LocalGet(leftLocal),
				RefTest({nullable: false, heap: Type(box)}),
				LocalGet(rightLocal),
				RefTest({nullable: false, heap: Type(box)}),
				I32And,
				If(null),
				LocalGet(leftLocal),
				RefCast({nullable: false, heap: Type(box)}),
				StructGet(box, 0),
				LocalGet(rightLocal),
				RefCast({nullable: false, heap: Type(box)}),
				StructGet(box, 0),
				comparison,
				LocalSet(output),
				Else
			]);
		}
		var leftBytes = allocateLocal(Ref({nullable: false, heap: Type(plan.bytesTypeIndex)})),
			rightBytes = allocateLocal(Ref({nullable: false, heap: Type(plan.bytesTypeIndex)}));
		instructions = instructions.concat([
			LocalGet(leftLocal),
			RefTest({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			LocalGet(rightLocal),
			RefTest({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			I32And,
			If(null),
			LocalGet(leftLocal),
			RefCast({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			LocalSet(leftBytes),
			LocalGet(rightLocal),
			RefCast({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			LocalSet(rightBytes)
		]);
		instructions = instructions.concat(bytesEqual(output, leftBytes, rightBytes));
		instructions = instructions.concat([
			Else,
			LocalGet(leftLocal),
			RefCast({nullable: true, heap: Eq}),
			LocalGet(rightLocal),
			RefCast({nullable: true, heap: Eq}),
			RefEq,
			LocalSet(output)
		]);
		instructions = instructions.concat(nullaryEnumEqual(output, leftLocal, rightLocal));
		instructions.push(End);
		for (_ in boxedTypes)
			instructions.push(End);
		// Numbers are equal by value, whatever their boxes (WasmNumberBoxes); neither kind is NONE, which is zero.
		var left = numberLocals(), right = numberLocals();
		return readNumberBox(leftLocal, left.kind, left.integer, left.number)
			.concat(readNumberBox(rightLocal, right.kind, right.integer, right.number))
			.concat([LocalGet(left.kind), I32Eqz, LocalGet(right.kind), I32Eqz, I32Or, I32Eqz, If(null)])
			.concat(WasmNumberBoxes.equal(left.kind, left.integer, left.number, right.kind, right.integer,
			right.number))
			.concat([LocalSet(output), Else])
			.concat(instructions)
			.concat([End]);
	}

	/** Two values of the same enum are equal when they are the same constructor and it takes no arguments. */
	function nullaryEnumEqual(output:Int, leftLocal:Int, rightLocal:Int):Array<WasmInstruction> {
		var instructions:Array<WasmInstruction> = [];
		for (enumDecl in plan.program.enums) {
			var nullary = [
				for (index in 0...enumDecl.cases.length)
					if (enumDecl.cases[index].params.length == 0) index
			];
			if (nullary.length == 0)
				continue;
			var base = plan.enumType(enumDecl.name);
			instructions = instructions.concat([
				LocalGet(leftLocal),
				RefTest({nullable: false, heap: Type(base)}),
				LocalGet(rightLocal),
				RefTest({nullable: false, heap: Type(base)}),
				I32And,
				If(null),
				LocalGet(leftLocal),
				RefCast({nullable: false, heap: Type(base)}),
				StructGet(base, 0),
				LocalGet(rightLocal),
				RefCast({nullable: false, heap: Type(base)}),
				StructGet(base, 0),
				I32Eq,
				If(null),
				LocalGet(leftLocal),
				RefCast({nullable: false, heap: Type(base)}),
				StructGet(base, 0)
			]);
			for (position in 0...nullary.length) {
				if (position > 0)
					instructions.push(LocalGet(leftLocal));
				if (position > 0)
					instructions = instructions.concat([
						RefCast({nullable: false, heap: Type(base)}),
						StructGet(base, 0)
					]);
				instructions = instructions.concat([I32Const(nullary[position]), I32Eq]);
				if (position > 0)
					instructions.push(I32Or);
			}
			// Only ever upgrades the result: the same object is already equal by reference.
			instructions = instructions.concat([LocalGet(output), I32Or, LocalSet(output), End, End]);
		}
		return instructions;
	}

	/**
	 * Reads the number the Dynamic in `valueLocal` holds into the locals `kind`, `integer` (an i64) and `number` (an f64),
	 * as `WasmNumberBoxes` describes: a width's box is a subtype of its family's, and a UInt64 past the Int64 range reads
	 * as unsigned.
	 */
	function readNumberBox(valueLocal:Int, kind:Int, integer:Int, number:Int):Array<WasmInstruction> {
		function test(type:IrType):Array<WasmInstruction>
			return [LocalGet(valueLocal), RefTest({nullable: false, heap: Type(plan.boxedPrimitiveType(type))})];
		function payload(core:IrType):Array<WasmInstruction> {
			var box = plan.boxedPrimitiveType(core);
			return [LocalGet(valueLocal), RefCast({nullable: false, heap: Type(box)}), StructGet(box, 0)];
		}
		return [I32Const(WasmNumberBoxes.NONE),
			LocalSet(kind)].concat(test(I32)).concat([If(null)]).concat(payload(I32))
			.concat([I64ExtendI32S, LocalSet(integer), I32Const(WasmNumberBoxes.INTEGER), LocalSet(kind), Else])
			.concat(test(I64))
			.concat([If(null)])
			.concat(payload(I64))
			.concat([LocalTee(integer), I64Const(0), I64LtS])
			.concat(test(U64))
			.concat([
				I32And, If(WasmValueType.I32), I32Const(WasmNumberBoxes.UNSIGNED), Else,
				I32Const(WasmNumberBoxes.INTEGER), End,
				LocalSet(kind), Else
			])
			.concat(test(F64))
			.concat([If(null)])
			.concat(payload(F64))
			.concat([LocalSet(number), I32Const(WasmNumberBoxes.FLOAT), LocalSet(kind), End, End, End]);
	}

	/** The three locals a box reader reads into (`readNumberBox`): the kind, the i64 and the f64. */
	function numberLocals():{kind:Int, integer:Int, number:Int} return {
		kind: allocateLocal(WasmValueType.I32),
		integer: allocateLocal(WasmValueType.I64),
		number: allocateLocal(WasmValueType.F64)
	};

	/**
	 * A Dynamic as `target` (`I32`, `I64` or `F64`): a number by the box reader, a Bool as its Int, null as zero; anything
	 * else traps.
	 */
	function dynamicNumber(valueLocal:Int, outputLocal:Int, target:IrType):Array<WasmInstruction> {
		var read = numberLocals(), bool = plan.boxedPrimitiveType(Bool);
		var result:WasmValueType = valueType(target);
		var numeric:Array<WasmInstruction> = switch target {
			case F64: WasmNumberBoxes.asFloat(read.kind, read.integer, read.number);
			case I64: [
				LocalGet(read.kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(result), LocalGet(read.number),
				I64FromF64, Else,
				LocalGet(read.integer), End
			];
			default: [
				LocalGet(read.kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(result), LocalGet(read.number),
				I32FromF64, Else,
				LocalGet(read.integer), I32WrapI64, End
			];
		};
		var zero:WasmInstruction = switch target {
			case F64: F64Const(0);
			case I64: I64Const(0);
			default: I32Const(0);
		};
		var fromBool:Array<WasmInstruction> = switch target {
			case F64: [F64ConvertI32S];
			case I64: [I64ExtendI32S];
			default: [];
		};
		return [LocalGet(valueLocal), RefIsNull, If(null), zero, LocalSet(outputLocal), Else]
			.concat(readNumberBox(valueLocal, read.kind, read.integer, read.number))
			.concat([LocalGet(read.kind), If(null)])
			.concat(numeric)
			.concat([
				LocalSet(outputLocal), Else, LocalGet(valueLocal), RefTest({nullable: false, heap: Type(bool)}),
				If(null),
				LocalGet(valueLocal), RefCast({nullable: false, heap: Type(bool)}), StructGet(bool, 0)
			])
			.concat(fromBool)
			.concat([LocalSet(outputLocal), Else, Unreachable, End, End, End]);
	}


	function dynamicTypeTest(valueLocal:Int, typeLocal:Int, outputLocal:Int,
			exact:Bool = false):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [I32Const(0), LocalSet(outputLocal)];
		var byClassId = !exact && gc.module.classSubtreeEnds >= 0 && plan.objectRootTypeIndex >= 0;
		if (byClassId)
			body = body.concat(classIdTypeTest(valueLocal, typeLocal));
		appendNumberTypeTests(body, valueLocal, typeLocal, outputLocal, exact);
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, Bool, plan.boxedPrimitiveType(Bool));
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, RawPtr, plan.boxedPrimitiveType(RawPtr));
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, Abstract("native_callback"),
			plan.boxedPrimitiveType(Abstract("native_callback")));
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, TypeRef, plan.boxedPrimitiveType(TypeRef));
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, Bytes, plan.bytesTypeIndex);
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, ManagedBytes, plan.managedBytesTypeIndex);
		var mapNames = [for (name in plan.mapTypes.keys()) name];
		mapNames.sort(Reflect.compare);
		for (name in mapNames)
			appendTypeTest(body, valueLocal, typeLocal, outputLocal, Abstract(name), plan.mapType(name));
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, Abstract("native_pointer"),
			plan.nativePointerTypeIndex);
		var iteratorTypes:Map<String, Bool> = [];
		for (fn in plan.program.functions) {
			var ir = fn.encodedBody();
			for (row in ir.rows())
				if (ir.opcode(row) == IrOpcode.TypeValue) {
					var type = ir.typeOperand(row);
					switch type {
						case Iterator(element) if (!iteratorTypes.exists(IrTypeIdentity.text(type))):
							iteratorTypes.set(IrTypeIdentity.text(type), true);
							appendTypeTest(body, valueLocal, typeLocal, outputLocal, type, plan.iteratorType(element));
						default:
					}
				}
		}
		// An exact test rejects every subclass, so each class needs its descendants.
		var children:Map<String, Array<String>> = [];
		if (exact)
			for (object in plan.program.objects)
				if (object.base != null) {
					var list = children.get(object.base);
					if (list == null)
						children.set(object.base, list = []);
					list.push(object.name);
				}
		function descendants(name:String):Array<String> {
			var result:Array<String> = [], pending = [name];
			while (pending.length > 0) {
				var direct = children.get(pending.pop());
				if (direct != null)
					for (child in direct) {
						result.push(child);
						pending.push(child);
					}
			}
			return result;
		}
		for (object in plan.program.objects) {
			// An object with a class id was answered by its id.
			if (byClassId && plan.program.classIds.ids.exists(object.name))
				continue;
			appendTypeTest(body, valueLocal, typeLocal, outputLocal, Obj(object.name), plan.objectType(object.name));
			if (exact)
				for (descendant in descendants(object.name)) {
					body.push(LocalGet(typeLocal));
					body.push(I32Const(plan.runtimeTypeIds.id(Obj(object.name))));
					body.push(I32Eq);
					body.push(If(null));
					body.push(LocalGet(valueLocal));
					body.push(RefTest({nullable: false, heap: Type(plan.objectType(descendant))}));
					body.push(If(null));
					body.push(I32Const(0));
					body.push(LocalSet(outputLocal));
					body.push(End);
					body.push(End);
				}
		}
		for (enumDecl in plan.program.enums)
			appendTypeTest(body, valueLocal, typeLocal, outputLocal, Enum(enumDecl.name), plan.enumType(enumDecl.name));
		appendArrayTypeTest(body, valueLocal, typeLocal, outputLocal);
		for (interfaceDecl in plan.program.interfaces)
			appendInterfaceTypeTest(body, valueLocal, typeLocal, outputLocal, interfaceDecl.name);
		return body;
	}

	/**
	 * The subtype test of an object with a class id, which returns; any other value goes on. The value's class is under a class with an
	 * id when `t <= c < end[t]` in the subtree table (`WasmModule.classSubtreeEnds`, in static data); an interface or a class without an
	 * id covers its ranges (`WasmModuleSupport.classIdTests`).
	 */
	function classIdTypeTest(valueLocal:Int, typeLocal:Int):Array<WasmInstruction> {
		var root = plan.objectRootTypeIndex, staticData = gc.globals.get(STATIC_DATA_GLOBAL);
		if (staticData == null)
			throw new InternalError("Wasm GC class subtree ends need the static data global");
		var count = plan.runtimeTypeIds.classHashes.length,
			base = compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE,
			classId = allocateLocal(I32),
			tested = allocateLocal(I32);
		var body:Array<WasmInstruction> = [
			LocalGet(valueLocal), RefTest({nullable: false, heap: Type(root)}), If(null),
			LocalGet(valueLocal), RefCast({nullable: false, heap: Type(root)}), StructGet(root, 0), I32Const(base),
			I32Sub,
			LocalTee(classId), I32Const(count), I32LtU, If(null),
			// Its own class.
			LocalGet(typeLocal), LocalGet(classId), I32Const(base), I32Add, I32Eq, If(null), I32Const(1), Return, End,
			LocalGet(typeLocal), I32Const(base), I32Sub, LocalTee(tested), I32Const(count), I32LtU, If(null),
			LocalGet(classId), LocalGet(tested), I32Sub, GlobalGet(staticData), LocalGet(tested),
			I32Const(gc.module.classSubtreeEnds >> 2), I32Add, ArrayGet(plan.staticDataTypeIndex), LocalGet(tested),
			I32Sub, I32LtU,
			Return, End
		];
		for (test in compiler.backend.wasm.WasmModuleSupport.classIdTests(plan.program, gc.module))
			body = body.concat([LocalGet(typeLocal), I32Const(test.typeId), I32Eq, If(null)])
				.concat(compiler.backend.wasm.WasmModuleSupport.classIdIn(classId, test.ranges))
				.concat([Return, End]);
		return body.concat([I32Const(0), Return, End, End]);
	}

	/** The body of the module's shared function for a Dynamic type test native. */
	public function typeTestBody(name:String, valueLocal:Int, typeLocal:Int, outputLocal:Int):Array<WasmInstruction>
		return name == "__closure_is_of_type" ? closureTypeTest(valueLocal, typeLocal,
			outputLocal) : dynamicTypeTest(valueLocal, typeLocal, outputLocal, name == "__std_is_exact_type");

	function closureTypeTest(valueLocal:Int, typeLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [I32Const(0), LocalSet(outputLocal)],
			seen:Map<String, Bool> = [];
		for (fn in plan.program.functions) {
			var ir = fn.encodedBody();
			for (row in ir.rows())
				if (ir.opcode(row) == IrOpcode.TypeValue) {
					var type = ir.typeOperand(row);
					switch type {
						case Function(_, _) if (!seen.exists(IrTypeIdentity.text(type))):
							seen.set(IrTypeIdentity.text(type), true);
							body = body.concat([
								LocalGet(typeLocal),
								I32Const(plan.runtimeTypeIds.id(type)),
								I32Eq,
								LocalGet(valueLocal),
								RefTest({nullable: false, heap: Type(plan.closureTypeIndex)}),
								I32And,
								If(null),
								LocalGet(valueLocal),
								RefCast({nullable: false, heap: Type(plan.closureTypeIndex)}),
								StructGet(plan.closureTypeIndex, WasmGcTypePlan.CLOSURE_SIGNATURE_FIELD),
								I32Const(plan.closureSignatureId(type)),
								I32Eq,
								LocalSet(outputLocal),
								End
							]);
						default:
					}
				}
		}
		return body;
	}

	/** Shared concatenation for enum stringification, kept outside each constructor arm. */
	public function enumStringConcatBody(left:Int, right:Int, destination:Int):Array<WasmInstruction>
		return concatStrings(left, right, destination);

	/** Read a field through its existing constructor type; formatting stays in the shared helper. */
	public function enumStringAccessorBody(typeName:String, constructor:Int,
			fields:Array<IrType>):Array<WasmInstruction> {
		var constructorType = plan.enumConstructorType(typeName, constructor),
			result = allocateLocal(plan.valueType(Dyn));
		var body:Array<WasmInstruction> = [];
		for (index in 0...fields.length) {
			var type = fields[index],
				field = allocateLocal(plan.valueType(type));
			body = body.concat([
				LocalGet(1),
				I32Const(index),
				I32Eq,
				If(null),
				LocalGet(0),
				RefCast({nullable: false, heap: Type(constructorType)}),
				StructGet(constructorType, plan.enumFieldIndex(typeName, constructor, index)),
				LocalSet(field)
			]);
			switch type {
				case EnumTag(_):
					body = body.concat([LocalGet(field), StructNew(plan.boxedPrimitiveType(I32)), LocalSet(result)]);
				case Nullable(_):
					body = body.concat([LocalGet(field), LocalSet(result)]);
				default:
					switch toDynamic(new IrValue(-1, "enumField", type), result, field) {
						case Handled(instructions): body = body.concat(instructions);
						case UseDefault: throw new InternalError('Cannot read enum string field $type');
					}
			}
			body = body.concat([LocalGet(result), Return, End]);
		}
		body = body.concat([RefNull(Any), Return]);
		return body;
	}

	function enumStringDataGet():WasmInstruction {
		var table = gc.enumStringTable;
		if (table == null)
			throw new InternalError("Missing GC enum string table");
		return table.narrow ? ArrayGetUnsigned(table.dataTypeIndex) : ArrayGet(table.dataTypeIndex);
	}

	/** Lazily materialize and cache one name from the shared passive enum string table. */
	public function enumStringNameBody(name:Int, result:Int):Array<WasmInstruction> {
		var table = gc.enumStringTable;
		if (table == null)
			throw new InternalError("Missing GC enum string table");
		var position = allocateLocal(I32),
			length = allocateLocal(I32),
			getData = enumStringDataGet();
		return [
			GlobalGet(table.cacheGlobal),
			LocalGet(name),
			ArrayGet(table.cacheTypeIndex),
			LocalTee(result),
			RefIsNull,
			If(null),
			GlobalGet(table.dataGlobal),
			I32Const(3),
			getData,
			LocalGet(name),
			I32Const(2),
			I32Mul,
			I32Add,
			LocalSet(position),
			GlobalGet(table.dataGlobal),
			LocalGet(position),
			getData,
			GlobalGet(table.dataGlobal),
			LocalGet(position),
			I32Const(1),
			I32Add,
			getData,
			LocalTee(length),
			ArrayNewData(plan.byteArrayTypeIndex, table.segment),
			I32Const(0),
			LocalGet(length),
			I32Const(0),
			StructNew(plan.bytesTypeIndex),
			LocalSet(result)
		].concat(countUnits(result)).concat([
			GlobalGet(table.cacheGlobal),
			LocalGet(name),
			LocalGet(result),
			ArraySet(table.cacheTypeIndex),
			End
		]);
	}

	/** The body of the module's shared Std.string(Dynamic) function. */
	public function stdStringBody(valueLocal:Int, outputLocal:Int):Array<WasmInstruction>
		return dynamicString(valueLocal, outputLocal);

	function dynamicString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [
			RefNull(Type(plan.bytesTypeIndex)),
			LocalSet(outputLocal),
			LocalGet(valueLocal),
			RefIsNull,
			If(null)
		];
		body = body.concat(stringLiteral("null", outputLocal));
		body = body.concat([
			Else,
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			If(null)
		]);
		body = body.concat([
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			LocalSet(outputLocal),
			Else
		]);
		body = body.concat(stringLiteral("Object", outputLocal));
		body = body.concat(dynamicObjectString(valueLocal, outputLocal));
		body = body.concat(dynamicNumberString(valueLocal, outputLocal));
		body = body.concat(dynamicBooleanString(valueLocal, outputLocal));
		// Std.string handles arrays in shared Haxeon source; use the same path for nested payloads.
		var arrayString = gc.functions.get(StdlibNames.VALUE_TEXT_OF_ARRAY),
			elements = plan.arrayElementTypes();
		if (arrayString != null && elements.length > 0) {
			var arrayType = plan.arrayType(elements[0]);
			body = body.concat([
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(arrayType)}),
				If(null),
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(arrayType)}),
				Call(arrayString),
				LocalSet(outputLocal),
				End
			]);
		}
		body = body.concat(dynamicMapString(valueLocal, outputLocal));
		body = body.concat(dynamicEnumString(valueLocal, outputLocal));
		body = body.concat([End, End]);
		return body;
	}

	/**
	 * A native map prints as a map does, `[key => value, ...]` (`ValueText.ofEntries`): one loop over its entries for each
	 * map kind the program uses, each key and value boxed and printed as Dynamic.
	 */
	function dynamicMapString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var names = [for (name in plan.mapTypes.keys()) name];
		if (names.length == 0)
			return [];
		names.sort(Reflect.compare);
		var concat = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__dynamic_text_concat"),
			recursive = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__std_string"),
			index = allocateLocal(I32),
			shown = allocateLocal(I32),
			part = allocateLocal(plan.valueType(Bytes)),
			element = allocateLocal(plan.valueType(Dyn)),
			body:Array<WasmInstruction> = [];
		function append():Void
			for (instruction in [LocalGet(outputLocal), LocalGet(part), Call(concat), LocalSet(outputLocal)])
				body.push(instruction);
		function appendLiteral(text:String):Void {
			for (instruction in stringLiteral(text, part))
				body.push(instruction);
			append();
		}
		for (name in names) {
			var mapType = plan.mapType(name),
				map = plan.mapPlan(name);
			/** Appends the text of the entry's key (`WasmGcMaps.KEYS`) or value (`WasmGcMaps.VALUES`). */
			function appendEntryPart(field:Int, type:IrType):Void {
				var arrayType = plan.arrayType(type),
					storage = plan.arrayStorageType(type),
					stored = allocateLocal(plan.valueType(type));
				for (instruction in [
					LocalGet(valueLocal),
					RefCast({nullable: false, heap: Type(mapType)}),
					StructGet(mapType, field),
					StructGet(arrayType, WasmGcTypePlan.arrayDataFieldIndex()),
					RefCast({nullable: false, heap: Type(storage)}),
					LocalGet(index),
					ArrayGet(storage),
					LocalSet(stored)
				])
					body.push(instruction);
				var boxed = switch toDynamic(new IrValue(-1, "map-entry", type), element, stored) {
					case Handled(instructions): instructions;
					case UseDefault: throw new InternalError('Wasm GC cannot box a $name entry as Dynamic');
				};
				for (instruction in boxed.concat([LocalGet(element), Call(recursive), LocalSet(part)]))
					body.push(instruction);
				append();
			}
			for (instruction in [
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(mapType)}),
				If(null)
			])
				body.push(instruction);
			for (instruction in stringLiteral("[", outputLocal))
				body.push(instruction);
			// Removed entries stay in place as tombstones: only live ones are shown.
			for (instruction in [
				I32Const(0),
				LocalSet(index),
				I32Const(0),
				LocalSet(shown),
				Block(null),
				Loop(null),
				LocalGet(index),
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(mapType)}),
				StructGet(mapType, WasmGcMaps.USED),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(mapType)}),
				StructGet(mapType, WasmGcMaps.LIVE),
				LocalGet(index),
				ArrayGet(plan.mapIndexTypeIndex),
				If(null),
				LocalGet(shown),
				If(null)
			])
				body.push(instruction);
			appendLiteral(", ");
			body.push(End);
			body.push(I32Const(1));
			body.push(LocalSet(shown));
			appendEntryPart(WasmGcMaps.KEYS, map.keyType);
			appendLiteral(" => ");
			appendEntryPart(WasmGcMaps.VALUES, map.valueType);
			for (instruction in [End, LocalGet(index), I32Const(1), I32Add, LocalSet(index), Br(0), End, End])
				body.push(instruction);
			appendLiteral("]");
			body.push(End);
		}
		return body;
	}

	/** One formatter reads constructor metadata and calls a typed field accessor. */
	function dynamicEnumString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var table = gc.enumStringTable;
		if (table == null)
			return [];
		var data = table.dataTypeIndex,
			getData = enumStringDataGet(),
			name = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__haxeon_enum_string_name"),
			row = allocateLocal(I32),
			remaining = allocateLocal(I32),
			caseIndex = allocateLocal(I32),
			cursor = allocateLocal(I32),
			accessor = allocateLocal(I32),
			field = allocateLocal(I32),
			count = allocateLocal(I32),
			kind = allocateLocal(I32),
			tag = allocateLocal(I32),
			dynamicValue = allocateLocal(plan.valueType(Dyn)),
			part = allocateLocal(plan.valueType(Bytes));
		var matcherType = gc.module.typeIndex(plan.wasmFunctionType([Dyn], Bool));
		var body:Array<WasmInstruction> = [
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(plan.enumRootTypeIndex)}),
			If(null),
			GlobalGet(table.dataGlobal),
			RefIsNull,
			If(null),
			I32Const(0),
			I32Const(table.words),
			ArrayNewData(data, table.segment),
			GlobalSet(table.dataGlobal),
			End,
			GlobalGet(table.dataGlobal),
			I32Const(0),
			getData,
			LocalSet(remaining),
			I32Const(4),
			LocalSet(row),
			Block(null),
			Loop(null),
			LocalGet(remaining),
			I32Eqz,
			If(null),
			I32Const(-1),
			LocalSet(row),
			Br(2),
			End,
			LocalGet(valueLocal),
			GlobalGet(table.dataGlobal),
			LocalGet(row),
			getData,
			CallIndirect(matcherType),
			BrIf(1),
			LocalGet(row),
			I32Const(3),
			I32Add,
			LocalSet(row),
			LocalGet(remaining),
			I32Const(1),
			I32Sub,
			LocalSet(remaining),
			Br(0),
			End,
			End
		];
		body = body.concat([
			LocalGet(row),
			I32Const(0),
			I32LtS,
			I32Eqz,
			If(null),
			GlobalGet(table.cacheGlobal),
			RefIsNull,
			If(null),
			I32Const(table.names),
			ArrayNewDefault(table.cacheTypeIndex),
			GlobalSet(table.cacheGlobal),
			End,
			LocalGet(valueLocal),
			RefCast({
				nullable: false,
				heap: Type(plan.enumRootTypeIndex)
			}),
			StructGet(plan.enumRootTypeIndex, 0),
			LocalSet(caseIndex),
			LocalGet(caseIndex),
			I32Const(0),
			I32LtS,
			I32Eqz,
			LocalGet(caseIndex),
			GlobalGet(table.dataGlobal),
			LocalGet(row),
			I32Const(1),
			I32Add,
			getData,
			I32LtS,
			I32And,
			If(null),
			GlobalGet(table.dataGlobal),
			LocalGet(row),
			I32Const(2),
			I32Add,
			getData,
			LocalGet(caseIndex),
			I32Const(3),
			I32Mul,
			I32Add,
			LocalSet(cursor),
			GlobalGet(table.dataGlobal),
			LocalGet(cursor),
			getData,
			Call(name),
			LocalSet(outputLocal)
		]);
		if ((gc.enumStringDescriptors != null && gc.enumStringDescriptors.hasPayload)) {
			var concat = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__dynamic_text_concat"),
				recursive = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__std_string"),
				accessorType = gc.module.typeIndex(plan.wasmFunctionType([Dyn, I32], Dyn));
			body = body.concat([
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				I32Const(2),
				I32Add,
				getData,
				LocalSet(accessor),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				I32Const(1),
				I32Add,
				getData,
				LocalTee(cursor),
				I32Eqz,
				I32Eqz,
				If(null),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				getData,
				LocalSet(count),
				LocalGet(cursor),
				I32Const(1),
				I32Add,
				LocalSet(cursor),
				I32Const(0),
				LocalSet(field),
				Block(null),
				Loop(null),
				LocalGet(field),
				LocalGet(count),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(field),
				If(null)
			]);
			body = body.concat(stringLiteral(",", part));
			body = body.concat([
				LocalGet(outputLocal),
				LocalGet(part),
				Call(concat),
				LocalSet(outputLocal),
				End,
				LocalGet(valueLocal),
				LocalGet(field),
				LocalGet(accessor),
				CallIndirect(accessorType),
				LocalSet(dynamicValue),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				getData,
				LocalSet(kind),
				LocalGet(kind),
				I32Const(EnumStringDescriptors.TAG),
				I32Eq,
				If(null)
			]);
			body = body.concat(stringLiteral("null", part));
			body = body.concat([
				LocalGet(dynamicValue),
				RefCast({nullable: false, heap: Type(plan.boxedPrimitiveType(I32))}),
				StructGet(plan.boxedPrimitiveType(I32), 0),
				LocalSet(tag),
				I32Const(0),
				LocalGet(tag),
				I32LtS,
				LocalGet(tag),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				I32Const(1),
				I32Add,
				getData,
				I32LeS,
				I32And,
				If(null),
				GlobalGet(table.dataGlobal),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				I32Const(2),
				I32Add,
				getData,
				LocalGet(tag),
				I32Const(1),
				I32Sub,
				I32Add,
				getData,
				Call(name),
				LocalSet(part),
				End,
				Else,
				LocalGet(dynamicValue),
				Call(recursive),
				LocalSet(part),
				End,
				LocalGet(outputLocal),
				LocalGet(part),
				Call(concat),
				LocalSet(outputLocal),
				LocalGet(cursor),
				I32Const(3),
				I32Add,
				LocalSet(cursor),
				LocalGet(field),
				I32Const(1),
				I32Add,
				LocalSet(field),
				Br(0),
				End,
				End
			]);
			body = body.concat(stringLiteral(")", part));
			body = body.concat([LocalGet(outputLocal), LocalGet(part), Call(concat), LocalSet(outputLocal), End]);
		}
		return body.concat([End, End, End]);
	}

	/**
	 * Objects print through their class's toString, or their class name without one, as on HL.
	 * Classes are tested most-derived first so exactly one toString runs.
	 */
	function dynamicObjectString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var program = plan.program,
			bases:Map<String, Null<String>> = [for (object in program.objects) object.name => object.base];
		function depth(name:String):Int {
			var base = bases.get(name);
			return base == null || !bases.exists(base) ? 0 : depth(base) + 1;
		}
		var classes = [
			for (object in program.objects)
				if (!object.isValue && plan.objectTypeIndices.exists(object.name)) object.name
		];
		classes.sort((left, right) -> depth(right) - depth(left));
		// Appended in place: the chain has an arm per class, so rebuilding the array each time is quadratic.
		var body:Array<WasmInstruction> = [];
		for (name in classes) {
			var objectType = plan.objectType(name),
				method = IrReachability.stringMethod(program, name),
				methodIndex = method == null ? null : gc.functions.get(method);
			body.push(LocalGet(valueLocal));
			body.push(RefTest({nullable: false, heap: Type(objectType)}));
			body.push(If(null));
			for (instruction in (methodIndex == null ? stringLiteral(name, outputLocal) : [
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(objectType)}),
				Call(methodIndex),
				LocalSet(outputLocal)
			]))
				body.push(instruction);
			body.push(Else);
		}
		for (_ in classes)
			body.push(End);
		return body;
	}

	/** The text of a number, by the box reader (`WasmNumberBoxes`): an integer past the Int64 range unsigned. */
	function dynamicNumberString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var read = numberLocals(), formatter = gc.functions.get(StdlibNames.FLOAT_TEXT_FORMAT);
		var body = readNumberBox(valueLocal, read.kind, read.integer, read.number);
		if (formatter != null)
			body = body.concat([
				LocalGet(read.kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(null), LocalGet(read.number),
				Call(formatter),
				LocalSet(outputLocal), End
			]);
		for (unsigned in [false, true])
			body = body.concat([
				LocalGet(read.kind),
				I32Const(unsigned ? WasmNumberBoxes.UNSIGNED : WasmNumberBoxes.INTEGER),
				I32Eq,
				If(null)
			]).concat(int64String(read.integer, outputLocal, unsigned)).concat([End]);
		return body;
	}

	/**
	 * An Int64 in decimal, as `%lld` prints it, or for an `unsigned` one its bits as `%llu` does: the magnitude's digits by
	 * unsigned division from the last, then the sign. The magnitude of the minimum Int64 is 2^63, which its bits read
	 * unsigned hold.
	 */
	function int64String(valueLocal:Int, outputLocal:Int, unsigned = false):Array<WasmInstruction> {
		var magnitude = allocateLocal(I64),
			negative = allocateLocal(I32),
			position = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			byteArray = plan.byteArrayTypeIndex;
		function putCharacter(character:Array<WasmInstruction>):Array<WasmInstruction>
			return [LocalGet(storage), LocalGet(position)].concat(character)
				.concat([ArraySet(byteArray), LocalGet(position), I32Const(1), I32Sub, LocalSet(position)]);
		var body:Array<WasmInstruction> = (unsigned ? [I32Const(0)] : [LocalGet(valueLocal), I64Const(0),
			I64LtS]).concat([
				LocalTee(negative),
				If(I64),
				I64Const(0),
				LocalGet(valueLocal),
				I64Sub,
				Else,
				LocalGet(valueLocal),
				End,
				LocalSet(magnitude),
				I32Const(20),
				ArrayNewDefault(byteArray),
				LocalSet(storage),
				I32Const(19),
				LocalSet(position),
				Loop(null)
			]);
		body =
			body.concat(putCharacter([LocalGet(magnitude), I64Const(10), I64RemU, I32WrapI64, I32Const(48), I32Add]));
		body = body.concat([
			LocalGet(magnitude),
			I64Const(10),
			I64DivU,
			LocalTee(magnitude),
			I64Eqz,
			I32Eqz,
			BrIf(0),
			End,
			LocalGet(negative),
			If(null)
		]);
		body = body.concat(putCharacter([I32Const(45)]));
		return body.concat([
			End,
			LocalGet(storage),
			LocalGet(position),
			I32Const(1),
			I32Add,
			I32Const(19),
			LocalGet(position),
			I32Sub,
			I32Const(19),
			LocalGet(position),
			I32Sub,
			StructNew(plan.bytesTypeIndex),
			LocalSet(outputLocal)
		]);
	}

	/**
	 * Int64 parsing as `strtoll` accepts it (`native/runtime/int64.c`): leading whitespace, an optional
	 * sign, then decimal digits to the end. Digits accumulate negatively so the minimum value parses;
	 * null, empty, malformed and out-of-range input fail.
	 */
	function int64Parse(textLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var length = allocateLocal(I32),
			index = allocateLocal(I32),
			character = allocateLocal(I32),
			negative = allocateLocal(I32),
			digit = allocateLocal(I64),
			value = allocateLocal(I64),
			minimum = allocateLocal(I64),
			limit = allocateLocal(I64),
			fail = trapInstructions();
		function failWhen(condition:Array<WasmInstruction>):Array<WasmInstruction>
			return condition.concat([If(null)]).concat(fail).concat([End]);
		var loadCharacter:Array<WasmInstruction> = [
			LocalGet(textLocal),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(textLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(index),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			LocalSet(character)
		],
			belowLength:Array<WasmInstruction> = [
				LocalGet(index),
				LocalGet(length),
				I32LtS
			],
			advance:Array<WasmInstruction> = [
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalSet(index)
			];
		// I64Const takes a 32-bit operand: build Int64.MIN and MIN / 10 at run time.
		var body:Array<WasmInstruction> = [
			I64Const(1),
			I64Const(63),
			I64Shl,
			LocalTee(minimum),
			I64Const(10),
			I64DivS,
			LocalSet(limit),
			I64Const(0),
			LocalSet(value),
			I32Const(0),
			LocalSet(index),
			I32Const(0),
			LocalSet(negative)
		];
		body = body.concat(failWhen([LocalGet(textLocal), RefIsNull]));
		body = body.concat([LocalGet(textLocal), StructGet(plan.bytesTypeIndex, 2), LocalSet(length)]);
		// Skip ASCII whitespace: space and \t through \r.
		body = body.concat([Block(null), Loop(null)])
			.concat(belowLength)
			.concat([I32Eqz, BrIf(1)])
			.concat(loadCharacter);
		body = body.concat([
			LocalGet(character),
			I32Const(32),
			I32Eq,
			LocalGet(character),
			I32Const(9),
			I32Sub,
			I32Const(5),
			I32LtS,
			LocalGet(character),
			I32Const(9),
			I32LtS,
			I32Eqz,
			I32And,
			I32Or,
			I32Eqz,
			BrIf(1)
		]).concat(advance).concat([
			Br(0),
			End,
			End
		]);
		body = body.concat(belowLength).concat([If(null)]).concat(loadCharacter);
		body = body.concat([
			LocalGet(character),
			I32Const(45),
			I32Eq,
			LocalTee(negative),
			LocalGet(character),
			I32Const(43),
			I32Eq,
			I32Or,
			If(null)
		]).concat(advance).concat([
			End,
			End
		]);
		// At least one digit is required.
		body = body.concat(failWhen(belowLength.concat([I32Eqz])));
		body = body.concat([Block(null), Loop(null)])
			.concat(belowLength)
			.concat([I32Eqz, BrIf(1)])
			.concat(loadCharacter);
		body = body.concat([LocalGet(character), I32Const(48), I32Sub, LocalSet(character)]);
		body = body.concat(failWhen([
			LocalGet(character),
			I32Const(10),
			I32LtS,
			LocalGet(character),
			I32Const(0),
			I32LtS,
			I32Eqz,
			I32And,
			I32Eqz
		]));
		body = body.concat([LocalGet(character), I64ExtendI32S, LocalSet(digit)]);
		// value * 10 - digit must stay >= Int64.MIN.
		body = body.concat(failWhen([LocalGet(value), LocalGet(limit), I64LtS]));
		body = body.concat([LocalGet(value), I64Const(10), I64Mul, LocalSet(value)]);
		body = body.concat(failWhen([LocalGet(value), LocalGet(minimum), LocalGet(digit), I64Add, I64LtS]));
		body = body.concat([LocalGet(value), LocalGet(digit), I64Sub, LocalSet(value)]).concat(advance).concat([
			Br(0),
			End,
			End
		]);
		body = body.concat([LocalGet(negative), I32Eqz, If(null)]);
		body = body.concat(failWhen([LocalGet(value), LocalGet(minimum), I64Eq]));
		return body.concat([
			I64Const(0),
			LocalGet(value),
			I64Sub,
			LocalSet(value),
			End,
			LocalGet(value),
			LocalSet(outputLocal)
		]);
	}

	/** String.startsWith / endsWith: a null string counts as empty, as in `native/runtime/strings.c`. */
	function stringAffix(valueLocal:Int, affixLocal:Int, outputLocal:Int, suffix:Bool):Array<WasmInstruction> {
		var valueLength = allocateLocal(I32),
			affixLength = allocateLocal(I32),
			start = allocateLocal(I32),
			index = allocateLocal(I32),
			body:Array<WasmInstruction> = [];
		function characterAt(stringLocal:Int, position:Array<WasmInstruction>):Array<WasmInstruction>
			return [
				LocalGet(stringLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(stringLocal),
				StructGet(plan.bytesTypeIndex, 1)
			].concat(position).concat([
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex)
			]);
		for (entry in [
			{string: valueLocal, length: valueLength},
			{string: affixLocal, length: affixLength}
		])
			body = body.concat([
				LocalGet(entry.string),
				RefIsNull,
				If(I32),
				I32Const(0),
				Else,
				LocalGet(entry.string),
				StructGet(plan.bytesTypeIndex, 2),
				End,
				LocalSet(entry.length)
			]);
		body = body.concat([I32Const(0), LocalSet(outputLocal), I32Const(0), LocalSet(index)]);
		body = body.concat(suffix ? [LocalGet(valueLength), LocalGet(affixLength), I32Sub, LocalSet(start)] : [
			I32Const(0),
			LocalSet(start)
		]);
		body = body.concat([
			LocalGet(affixLength),
			LocalGet(valueLength),
			I32LeS,
			If(null),
			I32Const(1),
			LocalSet(outputLocal),
			Block(null),
			Loop(null)
		]);
		body = body.concat([LocalGet(index), LocalGet(affixLength), I32LtS, I32Eqz, BrIf(1)]);
		body = body.concat(characterAt(valueLocal, [LocalGet(start), LocalGet(index), I32Add]));
		body = body.concat(characterAt(affixLocal, [LocalGet(index)]));
		return body.concat([
			I32Eq,
			I32Eqz,
			If(null),
			I32Const(0),
			LocalSet(outputLocal),
			Br(2),
			End,
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(0),
			End,
			End,
			End
		]);
	}

	public function integerValueString(value:Int, outputLocal:Int):Array<WasmInstruction> {
		var negative = allocateLocal(I32),
			position = allocateLocal(I32),
			digit = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			body:Array<WasmInstruction> = [
				LocalGet(value),
				I32Const(0),
				I32LtS,
				LocalSet(negative),
				I32Const(11),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage),
				I32Const(10),
				LocalSet(position),
				LocalGet(value),
				I32Eqz,
				If(null),
				LocalGet(storage),
				LocalGet(position),
				I32Const(48),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(position),
				I32Const(1),
				I32Sub,
				LocalSet(position),
				Else,
				Block(null),
				Loop(null),
				LocalGet(value),
				I32Eqz,
				BrIf(1),
				LocalGet(value),
				I32Const(10),
				I32RemS,
				LocalSet(digit),
				LocalGet(digit),
				I32Const(0),
				I32LtS,
				If(I32),
				I32Const(0),
				LocalGet(digit),
				I32Sub,
				Else,
				LocalGet(digit),
				End,
				I32Const(48),
				I32Add,
				LocalSet(digit),
				LocalGet(storage),
				LocalGet(position),
				LocalGet(digit),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(position),
				I32Const(1),
				I32Sub,
				LocalSet(position),
				LocalGet(value),
				I32Const(10),
				I32DivS,
				LocalSet(value),
				Br(0),
				End,
				End,
				End,
				LocalGet(negative),
				If(null),
				LocalGet(storage),
				LocalGet(position),
				I32Const(45),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(position),
				I32Const(1),
				I32Sub,
				LocalSet(position),
				End,
				LocalGet(storage),
				LocalGet(position),
				I32Const(1),
				I32Add,
				I32Const(10),
				LocalGet(position),
				I32Sub,
				I32Const(10),
				LocalGet(position),
				I32Sub,
				StructNew(plan.bytesTypeIndex),
				LocalSet(outputLocal)
			];
		return body;
	}

	function dynamicBooleanString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var boxType = plan.boxedPrimitiveType(Bool),
			body:Array<WasmInstruction> = [
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(boxType)}),
				If(null)
			];
		body = body.concat([
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(boxType)}),
			StructGet(boxType, 0),
			If(null)
		]);
		body = body.concat(stringLiteral("true", outputLocal));
		body = body.concat([Else]);
		body = body.concat(stringLiteral("false", outputLocal));
		body = body.concat([End, End]);
		return body;
	}

	function appendTypeTest(body:Array<WasmInstruction>, valueLocal:Int, typeLocal:Int, outputLocal:Int,
			haxeType:IrType, wasmType:Int):Void {
		body.push(LocalGet(typeLocal));
		body.push(I32Const(plan.runtimeTypeIds.id(haxeType)));
		body.push(I32Eq);
		body.push(If(null));
		body.push(LocalGet(valueLocal));
		body.push(RefTest({nullable: false, heap: Type(wasmType)}));
		body.push(LocalSet(outputLocal));
		body.push(End);
	}

	/**
	 * `value is T` for each number type `T`: a box whose own type widens to `T` without loss (ADR 0024 decision 5), or for an
	 * exact test, a box of `T` itself. A width's box is a subtype of its family's, so a family's box is told from its widths'.
	 */
	function appendNumberTypeTests(body:Array<WasmInstruction>, valueLocal:Int, typeLocal:Int, outputLocal:Int,
			exact:Bool):Void
		for (target in WasmNumberBoxes.TYPES) {
			var sources = [
				for (source in WasmNumberBoxes.TYPES)
					if (IrTypeIdentity.same(source, target)
					|| (!exact && IrTypeTools.widens(source, target))) source
			];
			body.push(LocalGet(typeLocal));
			body.push(I32Const(plan.runtimeTypeIds.id(target)));
			body.push(I32Eq);
			body.push(If(null));
			for (index in 0...sources.length) {
				var source = sources[index], box = plan.boxedPrimitiveType(source);
				body.push(LocalGet(valueLocal));
				body.push(RefTest({nullable: false, heap: Type(box)}));
				// A family's box answers for its widths too: exclude those the test does not accept.
				for (member in WasmNumberBoxes.members(source))
					if (!IrTypeIdentity.same(member, source)
						&& !Lambda.exists(sources, s -> IrTypeIdentity.same(s, member))) {
						body.push(LocalGet(valueLocal));
						body.push(RefTest({nullable: false, heap: Type(plan.boxedPrimitiveType(member))}));
						body.push(I32Eqz);
						body.push(I32And);
					}
				if (index > 0)
					body.push(I32Or);
			}
			body.push(LocalSet(outputLocal));
			body.push(End);
		}

	function appendArrayTypeTest(body:Array<WasmInstruction>, valueLocal:Int, typeLocal:Int, outputLocal:Int):Void {
		body.push(LocalGet(typeLocal));
		body.push(I32Const(plan.runtimeTypeIds.id(Array(Dyn))));
		body.push(I32Eq);
		body.push(If(null));
		var elements = plan.arrayElementTypes();
		if (elements.length == 0)
			body.push(I32Const(0));
		else {
			body.push(LocalGet(valueLocal));
			body.push(RefTest({nullable: false, heap: Type(plan.arrayType(elements[0]))}));
		}
		body.push(LocalSet(outputLocal));
		body.push(End);
	}

	function appendInterfaceTypeTest(body:Array<WasmInstruction>, valueLocal:Int, typeLocal:Int, outputLocal:Int,
			interfaceName:String):Void {
		body.push(LocalGet(typeLocal));
		body.push(I32Const(plan.runtimeTypeIds.id(Virtual(interfaceName))));
		body.push(I32Eq);
		body.push(If(null));
		body.push(I32Const(0));
		for (implementorType in plan.interfaceImplementors(interfaceName)) {
			body.push(LocalGet(valueLocal));
			body.push(RefTest({nullable: false, heap: Type(implementorType)}));
			body.push(I32Or);
		}
		body.push(LocalSet(outputLocal));
		body.push(End);
	}

	function dynamicIsObject(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(valueLocal), RefTest({nullable: false, heap: Eq})];
		var primitiveTypes:Array<IrType> = [
			IrType.I32,
			IrType.Bool,
			IrType.I64,
			IrType.F64,
			IrType.RawPtr,
			IrType.TypeRef,
			IrType.Abstract("native_callback")
		];
		for (type in primitiveTypes)
			body = body.concat([
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(plan.boxedPrimitiveType(type))}),
				I32Eqz,
				I32And
			]);
		body = body.concat([
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			I32Eqz,
			I32And,
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(plan.closureTypeIndex)}),
			I32Eqz,
			I32And,
			LocalSet(outputLocal)
		]);
		return body;
	}

	public function virtualCall(output:IrValue, receiver:IrValue, arguments:Array<IrValue>, targets:Array<{
		typeName:String,
		functionIndex:Int,
		argumentTypes:Array<IrType>,
		resultType:IrType
	}>, receiverLocal:Int, destination:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		// No class in the program implements the interface, so no receiver can reach this call; trap like Wasm32.
		if (targets.length == 0)
			return [Unreachable];
		var instructions:Array<WasmInstruction> = [];
		for (index in 0...targets.length) {
			var target = targets[index],
				objectType = plan.objectType(target.typeName);
			if (target.argumentTypes.length != argumentLocals.length + 1)
				throw new InternalError('Wasm GC interface target "${target.typeName}" has an incompatible argument count');
			instructions = instructions.concat([
				LocalGet(receiverLocal),
				RefTest({nullable: false, heap: Type(objectType)}),
				If(null),
				LocalGet(receiverLocal),
				RefCast({nullable: false, heap: Type(objectType)})
			]);
			for (argumentIndex in 0...argumentLocals.length)
				instructions = instructions.concat(virtualArgument(arguments[argumentIndex],
					target.argumentTypes[argumentIndex + 1],
					argumentLocals[argumentIndex]));
			instructions.push(Call(target.functionIndex));
			if ((switch (output.type) {
				case Void: false;
				default: true;
			}))
				instructions = instructions.concat(virtualResult(output, target.resultType, destination));
			instructions = instructions.concat(index < targets.length - 1 ? [Else] : [Else, Unreachable]);
		}
		for (_ in targets)
			instructions.push(End);
		return instructions;
	}

	function virtualArgument(argument:IrValue, targetType:IrType, sourceLocal:Int):Array<WasmInstruction> {
		if (WasmGcTypePlan.typeKey(argument.type) == WasmGcTypePlan.typeKey(targetType))
			return [LocalGet(sourceLocal)];
		var targetValue = new IrValue(-1, "virtual-argument", targetType),
			temporary = allocateLocal(valueType(targetType)),
			converted:WasmLoweringResult = UseDefault;
		switch [argument.type, targetType] {
			case [I32 | Bool | I64 | F64 | TypeRef | RawPtr, Dyn]:
				converted = toDynamic(argument, temporary, sourceLocal);
			case [Dyn, I32 | Bool | I64 | F64 | TypeRef | RawPtr]:
				converted = safeCast(targetValue, argument, temporary, sourceLocal);
			case [I32, Bool] | [Bool, I32]:
				return [LocalGet(sourceLocal)];
			case [I32, F64]:
				return [LocalGet(sourceLocal), F64ConvertI32S];
			case [F64, I32]:
				return [LocalGet(sourceLocal), I32FromF64];
			case [_, _]:
				return switch valueType(targetType) {
					case Ref(reference): [LocalGet(sourceLocal), RefCast(reference)];
					case _: throw new InternalError('Wasm GC cannot pass ${Std.string(argument.type)} to interface parameter ${Std.string(targetType)}');
				};
		}
		return requireHandled(converted).concat([LocalGet(temporary)]);
	}

	function virtualResult(output:IrValue, sourceType:IrType, destination:Int):Array<WasmInstruction> {
		// A sized result is returned in its compute type, and boxes at its width.
		if (IrTypeTools.isIntegerStorage(sourceType) && output.type.match(Dyn)) {
			var held = allocateLocal(valueType(IrTypeTools.valueType(sourceType)));
			return [LocalSet(held)].concat(requireHandled(toDynamic(new IrValue(-1, "virtual-result", sourceType),
				destination, held)));
		}
		sourceType = IrTypeTools.valueType(sourceType);
		if (WasmGcTypePlan.typeKey(output.type) == WasmGcTypePlan.typeKey(sourceType))
			return [LocalSet(destination)];
		var sourceValue = new IrValue(-1, "virtual-result", sourceType),
			temporary = allocateLocal(valueType(sourceType)),
			converted:WasmLoweringResult = UseDefault;
		switch [sourceType, output.type] {
			case [I32 | Bool | I64 | F64 | TypeRef | RawPtr, Dyn]:
				converted = toDynamic(sourceValue, destination, temporary);
			case [Dyn, I32 | Bool | I64 | F64 | TypeRef | RawPtr]:
				converted = safeCast(output, sourceValue, destination, temporary);
			case [I32, Bool] | [Bool, I32]:
				return [LocalSet(destination)];
			case [I32, F64]:
				return [LocalSet(temporary), LocalGet(temporary), F64ConvertI32S, LocalSet(destination)];
			case [F64, I32]:
				return [LocalSet(temporary), LocalGet(temporary), I32FromF64, LocalSet(destination)];
			case [_, _]:
				return switch [valueType(sourceType), valueType(output.type)] {
					// An implementation inherited from a generic base returns its erased result: narrow it to the interface's.
					case [Ref(_), Ref(target)]: [RefCast(target), LocalSet(destination)];
					case _: throw new InternalError('Wasm GC cannot return ${Std.string(sourceType)} from interface method as ${Std.string(output.type)}');
				};
		}
		return [LocalSet(temporary)].concat(requireHandled(converted));
	}

	/**
	 * `RuntimeData.loadI32` reads the word at a static data address. Wasm GC keeps static data in an
	 * immutable i32 array (little-endian words, as `i32.load` reads them), so addresses must be aligned.
	 */
	function staticDataLoadI32(addressLocal:Int, destination:Int):Array<WasmInstruction> {
		var global = gc.globals.get(STATIC_DATA_GLOBAL);
		if (global == null)
			throw new InternalError("Wasm GC RuntimeData.loadI32 requires static data from RuntimeData.address");
		var body:Array<WasmInstruction> = [LocalGet(addressLocal), I32Const(3), I32And, If(null)];
		body = body.concat(trapInstructions());
		return body.concat([
			End,
			GlobalGet(global),
			LocalGet(addressLocal),
			I32Const(2),
			I32ShrU,
			ArrayGet(plan.staticDataTypeIndex),
			LocalSet(destination)
		]);
	}

	public function lowerRuntimeCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		if (name == "__runtime_ascii_string" || name == StdlibNames.RUNTIME_DATA_ASCII_STRING) {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, Bytes)
				|| arguments.length != 1
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, I32)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC runtime asciiString signature");
			return asciiString(argumentLocals[0], outputLocal);
		}
		if (name == "__runtime_set_ascii" || name == StdlibNames.RUNTIME_DATA_SET_ASCII) {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, Void)
				|| arguments.length != 3
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, Bytes)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[1].type, I32)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[2].type, I32)
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC runtime setAscii signature");
			var text = argumentLocals[0];
			// The byte array traps an index outside it.
			return [
				LocalGet(text),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(text),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(argumentLocals[1]),
				I32Add,
				LocalGet(argumentLocals[2]),
				ArraySet(plan.byteArrayTypeIndex)
			];
		}
		if (name == "__wasm_memory_load_i32" || name == StdlibNames.RUNTIME_DATA_LOAD_I32) {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case I32: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC runtime memory.load i32 signature");
			return staticDataLoadI32(argumentLocals[0], outputLocal);
		}
		// A Float32 is an f32 already; a Float (FloatBits.toInt32) is rounded to 32 bits first.
		if (name == "__f32_to_i32_bits" || name == "__float_to_f32_bits") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, I32)
				|| arguments.length != 1
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, name == "__f32_to_i32_bits" ? F32 : F64)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm Float32 bit conversion signature");
			return [LocalGet(argumentLocals[0])].concat(name == "__float_to_f32_bits" ? [F32DemoteF64] : [])
				.concat([I32ReinterpretF32, LocalSet(outputLocal)]);
		}
		if (name == "__i32_to_f32_bits" || name == "__f32_bits_to_float") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, name == "__i32_to_f32_bits" ? F32 : F64)
				|| arguments.length != 1
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, I32)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm Float32 bit conversion signature");
			return [LocalGet(argumentLocals[0]),
				F32ReinterpretI32].concat(name == "__f32_bits_to_float" ? [F64PromoteF32] : [])
				.concat([LocalSet(outputLocal)]);
		}
		if (name == "__f64_to_i64_bits") {
			if ((switch (output.type) {
				case I64: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case F64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC FloatBits.toInt64 signature");
			return [LocalGet(argumentLocals[0]), I64ReinterpretF64, LocalSet(outputLocal)];
		}
		if (name == "__i64_to_f64_bits") {
			if ((switch (output.type) {
				case F64: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case I64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC FloatBits.fromInt64 signature");
			return [LocalGet(argumentLocals[0]), F64ReinterpretI64, LocalSet(outputLocal)];
		}
		if (name == "__math_is_finite") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case F64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC $name signature');
			var maxFinite = 1.7976931348623157e308;
			return [
				LocalGet(argumentLocals[0]),
				F64Const(maxFinite),
				F64Le,
				F64Const(-maxFinite),
				LocalGet(argumentLocals[0]),
				F64Le,
				I32And,
				LocalSet(outputLocal)
			];
		}
		if (name == "__math_is_nan") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case F64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC $name signature');
			return [
				LocalGet(argumentLocals[0]),
				LocalGet(argumentLocals[0]),
				F64Eq,
				I32Eqz,
				LocalSet(outputLocal)
			];
		}
		if (name == "__math_ceil") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case F64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Math.ceil signature");
			return [LocalGet(argumentLocals[0]), F64Ceil, I32FromF64, LocalSet(outputLocal)];
		}
		if (name == "__math_sqrt") {
			if ((switch (output.type) {
				case F64: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case F64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Math.sqrt signature");
			return [LocalGet(argumentLocals[0]), F64Sqrt, LocalSet(outputLocal)];
		}
		if (name == "__math_abs") {
			if ((switch (output.type) {
				case F64: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case F64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Math.abs signature");
			return [LocalGet(argumentLocals[0]), F64Abs, LocalSet(outputLocal)];
		}
		if (name == "__math_min" || name == "__math_max") {
			if ((switch (output.type) {
				case F64: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case F64: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case F64: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC Math.min/max signature");
			return [
				LocalGet(argumentLocals[0]),
				LocalGet(argumentLocals[1]),
				name == "__math_min" ? F64Min : F64Max,
				LocalSet(outputLocal)
			];
		}
		if (name == "__math_floor") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case F64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Math.floor signature");
			return [LocalGet(argumentLocals[0]), F64Floor, I32FromF64, LocalSet(outputLocal)];
		}
		if (name == "__math_round") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case F64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Math.round signature");
			// HashLink's (int)floor(x + 0.5).
			return [
				LocalGet(argumentLocals[0]),
				F64Const(0.5),
				F64Add,
				F64Floor,
				I32FromF64,
				LocalSet(outputLocal)
			];
		}
		if (name == "__std_int_f64") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case F64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Std.int(Float) signature");
			return [LocalGet(argumentLocals[0]), I32FromF64, LocalSet(outputLocal)];
		}
		// A sized integer held in its compute type, as a Dynamic (`IrInstructions.toDynSized`): a box of its width.
		var width = IrInstructions.sizedBoxWidth(name);
		if (width != null) {
			if (arguments.length != 1 || argumentLocals.length != 1
				|| !IrTypeIdentity.same(arguments[0].type, IrTypeTools.valueType(width)))
				throw new InternalError('Invalid Wasm GC $name signature');
			return toDynamic(new IrValue(-1, name, width), outputLocal, argumentLocals[0]);
		}
		if (name == "__std_int_dynamic") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case Dyn: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Std.int(Dynamic) signature");
			return dynamicNumber(argumentLocals[0], outputLocal, I32);
		}
		if (name == "__std_string") {
			// Converting a dynamic value tests every class in the program, so call sites share one function.
			if (gc.functions.exists("__std_string"))
				return UseDefault;
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case Dyn: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Std.string signature");
			return dynamicString(argumentLocals[0], outputLocal);
		}
		if (StringTools.startsWith(name, "$wasm:closure-receiver:")) {
			if (arguments.length != 2 || argumentLocals.length != 2)
				throw new InternalError("Invalid closure receiver query signature");
			var target = gc.closureProbeQueryTargets.get(name);
			if (target == null)
				throw new InternalError('Missing closure adapter marker for $name');
			var slot = gc.tableSlots.get(WasmGcModuleBuilder.gcClosureThunkName(target));
			// Without a reachable instance-closure thunk, this module cannot have created a matching adapter.
			if (slot == null)
				return [RefNull(Any), LocalSet(outputLocal)];
			return [
				LocalGet(argumentLocals[0]),
				RefTest({nullable: false, heap: Type(plan.closureTypeIndex)}),
				If(null),
				LocalGet(argumentLocals[0]),
				RefCast({nullable: false, heap: Type(plan.closureTypeIndex)}),
				StructGet(plan.closureTypeIndex, 0),
				I32Const(slot * 2),
				I32Eq,
				If(null),
				LocalGet(argumentLocals[0]),
				RefCast({nullable: false, heap: Type(plan.closureTypeIndex)}),
				StructGet(plan.closureTypeIndex, 1),
				LocalSet(outputLocal),
				Else,
				RefNull(Any),
				LocalSet(outputLocal),
				End,
				Else,
				RefNull(Any),
				LocalSet(outputLocal),
				End
			];
		}
		if (name == "__std_is_of_type" || name == "__std_is_exact_type" || name == "__exception_matches") {
			// An exact test against a known class needs no walk of the program's types.
			if (name == "__std_is_exact_type" && arguments.length == 2 && argumentLocals.length == 2) {
				var known = functionState().functionTypeConstants.get(arguments[1].id);
				switch known {
					case Obj(objectName):
						// A leaf struct has no subtypes: its own Wasm heap type answers, whatever the ids.
						if (plan.isLeafValueObject(objectName))
							return [
								LocalGet(argumentLocals[0]),
								RefTest({nullable: false, heap: Type(plan.objectType(objectName))}),
								LocalSet(outputLocal)
							];
						// Every other object is under the root, whose first field is the class's runtime type id, unique
						// in the module: one compare tells the class from its subclasses too.
						var root = plan.objectRootTypeIndex;
						if (root >= 0)
							return [
								I32Const(0),
								LocalSet(outputLocal),
								LocalGet(argumentLocals[0]),
								RefTest({nullable: false, heap: Type(root)}),
								If(null),
								LocalGet(argumentLocals[0]),
								RefCast({nullable: false, heap: Type(root)}),
								StructGet(root, 0),
								I32Const(plan.runtimeTypeIds.id(Obj(objectName))),
								I32Eq,
								LocalSet(outputLocal),
								End
							];
					default:
				}
			}
			// These test a value against every type in the program, so call sites share one function each.
			if (gc.functions.exists(name))
				return UseDefault;
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case Dyn: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case TypeRef: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError('Invalid Wasm GC $name signature');
			return dynamicTypeTest(argumentLocals[0], argumentLocals[1], outputLocal, name == "__std_is_exact_type");
		}
		if (name == "__reflect_is_enum") {
			if (arguments.length != 1
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, Dyn)
				|| !compiler.ir.verify.IrVerifier.sameType(output.type, Bool))
				throw new InternalError("Invalid Wasm GC enum kind query signature");
			return plan.enumRootTypeIndex < 0 ? [I32Const(0), LocalSet(outputLocal)] : [
				LocalGet(argumentLocals[0]),
				RefTest({nullable: false, heap: Type(plan.enumRootTypeIndex)}),
				LocalSet(outputLocal)
			];
		}
		if (name == "__reflect_is_function")
			return [
				LocalGet(argumentLocals[0]),
				RefTest({nullable: false, heap: Type(plan.closureTypeIndex)}),
				LocalSet(outputLocal)
			];
		if (name == WasmDynamicCalls.VARARGS_CALL) {
			var closure = allocateLocal(plan.valueType(WasmDynamicCalls.callbackType()));
			var body:Array<WasmInstruction> = [
				LocalGet(argumentLocals[0]),
				RefCast({nullable: false, heap: Type(plan.closureTypeIndex)}),
				LocalSet(closure)
			];
			var type = WasmDynamicCalls.callbackType();
			return body.concat(switch callClosure(WasmGcClosureAdapters.signature(gc.module, plan, type),
				WasmGcClosureAdapters.instanceType(gc.module, plan, type), [arguments[1]], closure, outputLocal,
				[argumentLocals[1]]) {
					case Handled(code): code;
					default: throw new InternalError("Missing varargs call lowering");
				});
		}
		if (name == "fun_compare") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (arguments[0].type) {
				case Dyn: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Dyn: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC Reflect.compareMethods signature");
			var left = argumentLocals[0],
				right = argumentLocals[1],
				closure = plan.closureTypeIndex;
			return [
				LocalGet(left),
				RefCast({nullable: true, heap: Eq}),
				LocalGet(right),
				RefCast({nullable: true, heap: Eq}),
				RefEq,
				LocalSet(outputLocal),
				LocalGet(left),
				RefTest({nullable: false, heap: Type(closure)}),
				LocalGet(right),
				RefTest({nullable: false, heap: Type(closure)}),
				I32And,
				If(null),
				LocalGet(left),
				RefCast({nullable: false, heap: Type(closure)}),
				StructGet(closure, 0),
				LocalGet(right),
				RefCast({nullable: false, heap: Type(closure)}),
				StructGet(closure, 0),
				I32Eq,
				LocalGet(left),
				RefCast({nullable: false, heap: Type(closure)}),
				StructGet(closure, 1),
				RefCast({nullable: true, heap: Eq}),
				LocalGet(right),
				RefCast({nullable: false, heap: Type(closure)}),
				StructGet(closure, 1),
				RefCast({nullable: true, heap: Eq}),
				RefEq,
				I32And,
				LocalSet(outputLocal),
				End
			];
		}
		if (name == "__reflect_is_object") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case Dyn: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Reflect.isObject signature");
			return dynamicIsObject(argumentLocals[0], outputLocal);
		}
		if (name == "__dynamic_object_type_id") {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError("Invalid dynamic object type ID signature");
			var root = plan.objectRootTypeIndex;
			if (root < 0)
				return [I32Const(0), LocalSet(outputLocal)];
			var body:Array<WasmInstruction> = [
				I32Const(0),
				LocalSet(outputLocal),
				LocalGet(argumentLocals[0]),
				RefTest({nullable: false, heap: Type(root)}),
				If(null),
				LocalGet(argumentLocals[0]),
				RefCast({nullable: false, heap: Type(root)}),
				StructGet(root, 0),
				LocalSet(outputLocal)
			];
			// A class's type id is its class id after CLASS_BASE: its hash is in the classes' table, in static data.
			var classHashes = plan.runtimeTypeIds.classHashes.length, staticData = gc.globals.get(STATIC_DATA_GLOBAL);
			if (classHashes > 0) {
				if (staticData == null)
					throw new InternalError("Wasm GC class hashes need the static data global");
				body = body.concat([
					LocalGet(outputLocal),
					I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
					I32Sub,
					I32Const(classHashes),
					I32LtU,
					If(null),
					GlobalGet(staticData),
					LocalGet(outputLocal),
					I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE - (gc.module.classHashTable >> 2)),
					I32Sub,
					ArrayGet(plan.staticDataTypeIndex),
					LocalSet(outputLocal),
					Else
				]);
			}
			var remapped = plan.runtimeTypeIds.remapped();
			for (pair in remapped)
				body = body.concat([
					LocalGet(outputLocal),
					I32Const(pair.id),
					I32Eq,
					If(null),
					I32Const(pair.hash),
					LocalSet(outputLocal),
					Else
				]);
			for (_ in remapped)
				body.push(End);
			if (classHashes > 0)
				body.push(End);
			body.push(End);
			return body;
		}
		if (name == "__dynamic_equal") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (arguments[0].type) {
				case Dyn: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Dyn: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC dynamic equality signature");
			return dynamicEqual(outputLocal, argumentLocals[0], argumentLocals[1]);
		}
		if (name == "__bytes_alloc") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case I32: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Bytes.alloc signature");
			return bytesAlloc(argumentLocals[0], outputLocal);
		}
		if (name == "__bytes_of_string") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Bytes.ofString signature");
			return bytesFromString(argumentLocals[0], outputLocal);
		}
		// Wasm strings are UTF-8 already: their length is the UTF-8 size, and writing one into bytes is a copy.
		if (name == "__string_utf8_length") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, I32)
				|| arguments.length != 1
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, Bytes)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC String UTF-8 length signature");
			return [
				LocalGet(argumentLocals[0]),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(outputLocal)
			];
		}
		// std.text.Storage reads a string at its byte offsets, which are what a TextIndex holds on Wasm (ADR 0012).
		if (name == "__string_byte_at") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, I32)
				|| arguments.length != 2
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, Bytes)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[1].type, I32)
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC String byte signature");
			var text = argumentLocals[0], offset = argumentLocals[1];
			// -1 outside the string, which no byte is.
			return [
				LocalGet(offset),
				I32Const(0),
				I32LtS,
				LocalGet(text),
				StructGet(plan.bytesTypeIndex, 2),
				LocalGet(offset),
				I32LeS,
				I32Or,
				If(null),
				I32Const(-1),
				LocalSet(outputLocal),
				Else
			].concat(stringByteAt(text, offset)).concat([
				LocalSet(outputLocal),
				End
			]);
		}
		if (name == "__string_byte_slice") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, Bytes)
				|| arguments.length != 3
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, Bytes)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[1].type, I32)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[2].type, I32)
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC String byte slice signature");
			// A copy, as substring makes: a slice sharing the bytes would keep a long text alive for a short piece of it.
			var text = argumentLocals[0],
				start = argumentLocals[1],
				end = argumentLocals[2],
				storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
			return [
				LocalGet(end),
				LocalGet(start),
				I32Sub,
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage),
				LocalGet(storage),
				I32Const(0),
				LocalGet(text),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(text),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(start),
				I32Add,
				LocalGet(end),
				LocalGet(start),
				I32Sub,
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
				LocalGet(storage),
				I32Const(0),
				LocalGet(end),
				LocalGet(start),
				I32Sub,
				I32Const(0),
				StructNew(plan.bytesTypeIndex),
				LocalSet(outputLocal)
			].concat(countUnits(outputLocal, text));
		}
		if (name == "__bytes_set_utf8") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, Void)
				|| arguments.length != 3
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, ManagedBytes)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[1].type, I32)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[2].type, Bytes)
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes UTF-8 write signature");
			var length = allocateLocal(I32);
			var body:Array<WasmInstruction> = [
				LocalGet(argumentLocals[2]),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(length)
			];
			body = body.concat(checkedByteRange(plan.managedBytesTypeIndex, argumentLocals[0], argumentLocals[1],
				length));
			return body.concat([
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(argumentLocals[1]),
				I32Add,
				LocalGet(argumentLocals[2]),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(argumentLocals[2]),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(length),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex)
			]);
		}
		if (name == "__bytes_length") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Bytes.length signature");
			return [
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 2),
				LocalSet(outputLocal)
			];
		}
		if (name == "__bytes_get") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC Bytes.get signature");
			// -1 outside the bytes, which no byte is: std.bytes.BytesBounds.get throws on it.
			return insideBytes(argumentLocals[0], argumentLocals[1], 1,
				managedByteGet(argumentLocals[0], argumentLocals[1], outputLocal), I32Const(-1), outputLocal);
		}
		if (name == "__bytes_try_set") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes.set signature");
			return insideBytes(argumentLocals[0], argumentLocals[1], 1,
				managedByteSet(argumentLocals[0], argumentLocals[1], argumentLocals[2]).concat([
					I32Const(1),
					LocalSet(outputLocal)
				]),
				I32Const(0), outputLocal);
		}
		if (name == "__bytes_try_blit") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 5
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[3].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[4].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 5)
				throw new InternalError("Invalid Wasm GC Bytes.blit signature");
			var body = byteRangeOutside(argumentLocals[0], argumentLocals[1], argumentLocals[4])
				.concat(byteRangeOutside(argumentLocals[2], argumentLocals[3], argumentLocals[4]))
				.concat([I32Or, If(null), I32Const(0), LocalSet(outputLocal), Else]);
			return body.concat([
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(argumentLocals[1]),
				I32Add,
				LocalGet(argumentLocals[2]),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(argumentLocals[2]),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(argumentLocals[3]),
				I32Add,
				LocalGet(argumentLocals[4]),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
				I32Const(1),
				LocalSet(outputLocal),
				End
			]);
		}
		if (name == "getI8" || name == "getU8" || name == "getI16" || name == "getU16") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC HXI small integer getter signature");
			var width = name == "getI8" || name == "getU8" ? 8 : 16,
				signed = name == "getI8" || name == "getI16";
			var body = managedByteGet(argumentLocals[0], argumentLocals[1], outputLocal);
			if (width == 16) {
				// Little-endian, like the C records these fields belong to.
				var high = allocateLocal(I32), next = allocateLocal(I32);
				body = body.concat([LocalGet(argumentLocals[1]), I32Const(1), I32Add, LocalSet(next)])
					.concat(managedByteGet(argumentLocals[0], next, high))
					.concat([
						LocalGet(outputLocal),
						LocalGet(high),
						I32Const(8),
						I32Shl,
						I32Or,
						LocalSet(outputLocal)
					]);
			}
			if (signed)
				body = body.concat([
					LocalGet(outputLocal),
					I32Const(32 - width),
					I32Shl,
					I32Const(32 - width),
					I32ShrS,
					LocalSet(outputLocal)
				]);
			return body;
		}
		if (name == "setI8" || name == "setU8" || name == "setI16" || name == "setU16") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI small integer setter signature");
			// Byte-array stores keep the low eight bits of the value.
			var body = managedByteSet(argumentLocals[0], argumentLocals[1], argumentLocals[2]);
			if (name == "setI16" || name == "setU16") {
				var high = allocateLocal(I32), next = allocateLocal(I32);
				body = body.concat([
					LocalGet(argumentLocals[2]),
					I32Const(8),
					I32ShrU,
					LocalSet(high),
					LocalGet(argumentLocals[1]),
					I32Const(1),
					I32Add,
					LocalSet(next)
				]).concat(managedByteSet(argumentLocals[0], next, high));
			}
			return body;
		}
		if (name == "__bytes_get_i32" || name == "getI32") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC Bytes.getInt32 signature");
			var body = managedByteGetI32(argumentLocals[0], argumentLocals[1], outputLocal);
			return name == "getI32" ? body : insideBytes(argumentLocals[0], argumentLocals[1], 4, body, I32Const(0),
				outputLocal);
		}
		if (name == "__bytes_try_set_i32" || name == "setI32") {
			if ((switch (output.type) {
				case Void: name != "setI32";
				case Bool: name == "setI32";
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes.setInt32 signature");
			return checkedWrite(name == "setI32", argumentLocals[0], argumentLocals[1], 4,
				managedByteSetI32(argumentLocals[0], argumentLocals[1], argumentLocals[2]), outputLocal);
		}
		if (name == "__bytes_try_set_float" || name == "setF32") {
			if ((switch (output.type) {
				case Void: name != "setF32";
				case Bool: name == "setF32";
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case F64: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes.setFloat signature");
			var floatBitsLocal = allocateLocal(I32);
			return checkedWrite(name == "setF32", argumentLocals[0], argumentLocals[1], 4, [
				LocalGet(argumentLocals[2]),
				F32DemoteF64,
				I32ReinterpretF32,
				LocalSet(floatBitsLocal)
			].concat(managedByteSetI32(argumentLocals[0], argumentLocals[1], floatBitsLocal)), outputLocal);
		}
		if (name == "getI64") {
			if ((switch (output.type) {
				case I64: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC HXI i64 getter signature");
			return managedByteGetI64(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (name == "setI64") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I64: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI i64 setter signature");
			return managedByteSetI64(argumentLocals[0], argumentLocals[1], argumentLocals[2]);
		}
		if (name == "__bytes_get_float" || name == "getF32") {
			if ((switch (output.type) {
				case F64: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC HXI f32 getter signature");
			var bits = allocateLocal(I32),
				body = managedByteGetI32(argumentLocals[0], argumentLocals[1], bits)
					.concat([LocalGet(bits), F32ReinterpretI32, F64PromoteF32, LocalSet(outputLocal)]);
			return name == "getF32" ? body : insideBytes(argumentLocals[0], argumentLocals[1], 4, body, F64Const(0),
				outputLocal);
		}
		if (name == "__bytes_get_double" || name == "getF64") {
			if ((switch (output.type) {
				case F64: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC HXI f64 getter signature");
			var bits = allocateLocal(I64),
				body = managedByteGetI64(argumentLocals[0], argumentLocals[1], bits)
					.concat([LocalGet(bits), F64ReinterpretI64, LocalSet(outputLocal)]);
			return name == "getF64" ? body : insideBytes(argumentLocals[0], argumentLocals[1], 8, body, F64Const(0),
				outputLocal);
		}
		if (name == "__bytes_try_set_double" || name == "setF64") {
			if ((switch (output.type) {
				case Void: name != "setF64";
				case Bool: name == "setF64";
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case F64: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI f64 setter signature");
			var bits = allocateLocal(I64);
			return checkedWrite(name == "setF64", argumentLocals[0], argumentLocals[1], 8, [
				LocalGet(argumentLocals[2]),
				I64ReinterpretF64,
				LocalSet(bits)
			].concat(managedByteSetI64(argumentLocals[0], argumentLocals[1], bits)),
				outputLocal);
		}
		if (name == "structCopy") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 4
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[3].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 4)
				throw new InternalError("Invalid Wasm GC HXI struct copy signature");
			return managedBytesCopy(argumentLocals[0], argumentLocals[1], argumentLocals[2], argumentLocals[3]);
		}
		if (name == "structCopyPointer") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			})
				|| arguments.length != 4
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[3].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 4)
				throw new InternalError("Invalid Wasm GC HXI pointer copy signature");
			return managedBytesCopyPointer(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		if (name == "structSetBorrowedBytes") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI borrowed-byte field setter signature");
			var rootsType = plan.arrayType(ManagedBytes),
				rootsLocal = allocateLocal(valueType(Array(ManagedBytes))),
				indexLocal = allocateLocal(I32),
				tokenLocal = allocateLocal(I32),
				body:Array<WasmInstruction> = [
					LocalGet(argumentLocals[2]),
					RefIsNull,
					If(null),
					I32Const(0),
					LocalSet(tokenLocal),
					Else
				];
			body = body.concat([
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 3),
				RefCast({nullable: false, heap: Type(rootsType)}),
				LocalSet(rootsLocal),
				LocalGet(argumentLocals[1]),
				I32Const(2),
				I32ShrU,
				I32Const(1),
				I32Add,
				LocalTee(indexLocal),
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayLengthFieldIndex()),
				I32LtS,
				I32Eqz,
				If(null)
			]);
			body = body.concat(trapInstructions());
			body = body.concat([
				End,
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(plan.arrayStorageType(ManagedBytes))}),
				LocalGet(indexLocal),
				ArrayGet(plan.arrayStorageType(ManagedBytes)),
				LocalGet(argumentLocals[2]),
				RefEq,
				I32Eqz,
				If(null)
			]);
			body = body.concat(trapInstructions());
			body = body.concat([End, I32Const(-2147483648), LocalGet(indexLocal), I32Or, LocalSet(tokenLocal)]);
			body.push(End);
			body = body.concat(managedByteSetI32(argumentLocals[0], argumentLocals[1], tokenLocal));
			return body;
		}
		if (name == "structUtf8Copy") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC HXI UTF-8 copy signature");
			return managedBytesFromUtf8String(argumentLocals[0], outputLocal);
		}
		if (name == "structSetUtf8") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 4
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[3].type) {
				case Bool: false;
				default: true;
			})
				|| argumentLocals.length != 4)
				throw new InternalError("Invalid Wasm GC HXI UTF-8 field setter signature");
			var rootsType = plan.arrayType(ManagedBytes),
				rootsStorageType = plan.arrayStorageType(ManagedBytes),
				rootsLocal = allocateLocal(valueType(Array(ManagedBytes))),
				indexLocal = allocateLocal(I32),
				utf8Local = allocateLocal(valueType(ManagedBytes)),
				tokenLocal = allocateLocal(I32),
				body:Array<WasmInstruction> = [
					LocalGet(argumentLocals[0]),
					StructGet(plan.managedBytesTypeIndex, 3),
					RefCast({
						nullable: false,
						heap: Type(rootsType)
					}),
					LocalSet(rootsLocal),
					LocalGet(argumentLocals[1]),
					I32Const(2),
					I32ShrU,
					I32Const(1),
					I32Add,
					LocalSet(indexLocal),
					LocalGet(indexLocal),
					LocalGet(rootsLocal),
					StructGet(rootsType, WasmGcTypePlan.arrayLengthFieldIndex()),
					I32LtS,
					I32Eqz,
					If(null)
				];
			body = body.concat(trapInstructions());
			body = body.concat([
				End,
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(rootsStorageType)}),
				LocalGet(indexLocal),
				RefNull(Type(plan.managedBytesTypeIndex)),
				ArraySet(rootsStorageType),
				LocalGet(argumentLocals[2]),
				RefIsNull,
				If(null),
				LocalGet(argumentLocals[3]),
				I32Eqz,
				If(null)
			]);
			body = body.concat(trapInstructions());
			body = body.concat([End, I32Const(0), LocalSet(tokenLocal), Else]);
			body = body.concat(managedBytesFromUtf8String(argumentLocals[2], utf8Local));
			body = body.concat([
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(rootsStorageType)}),
				LocalGet(indexLocal),
				LocalGet(utf8Local),
				ArraySet(rootsStorageType),
				I32Const(-2147483648),
				LocalGet(indexLocal),
				I32Or,
				LocalSet(tokenLocal),
				End
			]);
			body = body.concat(managedByteSetI32(argumentLocals[0], argumentLocals[1], tokenLocal));
			return body;
		}
		if (name == "__bytes_view" || name == "structSlice" || name == "__bytes_sub") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError('Invalid Wasm GC $name signature');
			return name == "__bytes_view"
				|| name == "structSlice" ? managedBytesView(argumentLocals[0], argumentLocals[1], argumentLocals[2],
				outputLocal) : managedBytesSub(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		if (name == "__bytes_compare") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC Bytes.compare signature");
			return managedBytesCompare(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (name == "__bytes_to_string") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Bytes.toString signature");
			return managedBytesToString(argumentLocals[0], outputLocal);
		}
		if (name == "__bytes_get_string") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes.getString signature");
			return managedBytesGetString(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		if (name == "__string_length") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || argumentLocals.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC string length signature");
			return compiler.backend.wasm.WasmUtf16Strings.length(utf8String(argumentLocals[0]),
				() -> allocateLocal(I32),
				outputLocal);
		}
		if (name == "__string_char_code_at")
			return stringCharCodeAt(output, arguments, outputLocal, argumentLocals);
		if (name == "__string_from_char_code")
			return stringFromCharCode(output, arguments, outputLocal, argumentLocals);
		if (name == "__string_char_at")
			return stringCharAt(output, arguments, outputLocal, argumentLocals);
		if (name == "__string_concat")
			return stringConcat(output, arguments, outputLocal, argumentLocals);
		if (name == "__string_equal") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC string equality signature");
			return bytesEqual(outputLocal, argumentLocals[0], argumentLocals[1]);
		}
		if (name == "__int64_to_string") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case I64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Int64.toStr signature");
			return int64String(argumentLocals[0], outputLocal);
		}
		if (name == "__int64_to_float") {
			if ((switch (output.type) {
				case F64: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case I64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Int64.toFloat signature");
			return [LocalGet(argumentLocals[0]), F64ConvertI64S, LocalSet(outputLocal)];
		}
		if (name == "__int64_parse") {
			if ((switch (output.type) {
				case I64: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Int64.parseString signature");
			return int64Parse(argumentLocals[0], outputLocal);
		}
		if (name == "__string_starts_with" || name == "__string_ends_with") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError('Invalid Wasm GC $name signature');
			return stringAffix(argumentLocals[0], argumentLocals[1], outputLocal, name == "__string_ends_with");
		}
		if (name == "__string_compare_full") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC full string comparison signature");
			return stringCompare(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (name == "__string_index_of" || name == "__string_index_of_from") {
			var expectedArguments = name == "__string_index_of" ? 2 : 3;
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != expectedArguments
				|| argumentLocals.length != expectedArguments
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			})
				|| (expectedArguments == 3 && (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})))
				throw new InternalError('Invalid Wasm GC $name signature');
			return stringIndexOf(argumentLocals[0], argumentLocals[1],
				expectedArguments == 3 ? argumentLocals[2] : null, outputLocal);
		}
		if (name == "__string_last_index_of" || name == "__string_last_index_of_from") {
			var expectedArguments = name == "__string_last_index_of" ? 2 : 3;
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != expectedArguments
				|| argumentLocals.length != expectedArguments
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			})
				|| (expectedArguments == 3 && (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})))
				throw new InternalError('Invalid Wasm GC $name signature');
			return stringLastIndexOf(argumentLocals[0], argumentLocals[1],
				expectedArguments == 3 ? argumentLocals[2] : null, outputLocal);
		}
		if (name == "__string_to_lower_case" || name == "__string_to_upper_case") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			}) || arguments.length != 1 || argumentLocals.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC $name signature');
			return stringCase(argumentLocals[0], outputLocal, name == "__string_to_lower_case");
		}
		if (name == "__string_split") {
			if (!Type.enumEq(output.type, Array(Bytes))
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (arguments[0].type) {
					case Bytes: false;
					default: true;
				})
					|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC String.split signature");
			return stringSplit(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (name == "__string_substring") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			})
				|| arguments.length != 3
				|| argumentLocals.length != 3
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC String.substring signature");
			return stringSubstring(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		// Dynamic array views are shared module functions (WasmGcDynamicArrays).
		if (WasmGcDynamicArrays.isOperation(name))
			return UseDefault;
		if (name == "__array_join_bytes") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			})
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (requireArrayElement(arguments[0].type)) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC Array<String>.join signature");
			return arrayJoinBytes(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_alloc_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array allocator signature for "$name"');
			var element = requireArrayElement(output.type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_alloc_" + suffix)
				throw new InternalError('Wasm GC array allocator "$name" does not match its $element result type');
			var length = argumentLocals[0];
			return [
				LocalGet(length),
				LocalGet(length),
				I32Const(8),
				I32Add,
				ArrayNewDefault(plan.arrayStorageType(element)),
				I32Const(plan.runtimeTypeIds.id(element)),
				StructNew(plan.arrayType(element)),
				LocalSet(outputLocal)
			];
		}
		if (StringTools.startsWith(name, "__array_copy_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array copy signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				resultElement = requireArrayElement(output.type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_copy_" + suffix
				|| WasmGcTypePlan.typeKey(resultElement) != WasmGcTypePlan.typeKey(element))
				throw new InternalError('Wasm GC array copy "$name" does not match its $element array');
			return arrayCopy(element, argumentLocals[0], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_concat_")) {
			if (arguments.length != 2 || argumentLocals.length != 2)
				throw new InternalError('Invalid Wasm GC array concat signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				resultElement = requireArrayElement(output.type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_concat_" + suffix
				|| WasmGcTypePlan.typeKey(requireArrayElement(arguments[1].type)) != WasmGcTypePlan.typeKey(element)
				|| WasmGcTypePlan.typeKey(resultElement) != WasmGcTypePlan.typeKey(element))
				throw new InternalError('Wasm GC array concat "$name" does not match its $element arrays');
			return arrayConcat(element, argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_push_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array push signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_push_" + suffix)
				throw new InternalError('Wasm GC array push "$name" does not match its $element array');
			var lengthLocal = allocateLocal(I32),
				arrayType = plan.arrayType(element),
				arrayLocal = argumentLocals[0];
			var body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(lengthLocal)
			];
			body = body.concat(arrayAppend(element, arrayLocal, lengthLocal, argumentLocals[1]));
			body = body.concat([LocalGet(lengthLocal), I32Const(1), I32Add, LocalSet(outputLocal)]);
			return body;
		}
		if (StringTools.startsWith(name, "__array_unshift_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array unshift signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_unshift_" + suffix
				|| WasmGcTypePlan.typeKey(arguments[1].type) != WasmGcTypePlan.typeKey(IrTypeTools.valueType(element)))
				throw new InternalError('Wasm GC array unshift "$name" does not match its $element array');
			return arrayUnshift(element, argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_insert_")) {
			if (arguments.length != 3 || argumentLocals.length != 3 || (switch (output.type) {
				case Void: false;
				default: true;
			}) || (switch (arguments[1].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array insert signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_insert_" + suffix
				|| WasmGcTypePlan.typeKey(arguments[2].type) != WasmGcTypePlan.typeKey(IrTypeTools.valueType(element)))
				throw new InternalError('Wasm GC array insert "$name" does not match its $element array');
			return arrayInsert(element, argumentLocals[0], argumentLocals[1], argumentLocals[2]);
		}
		if (StringTools.startsWith(name, "__array_pop_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array pop signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_pop_" + suffix)
				throw new InternalError('Wasm GC array pop "$name" does not match its $element array');
			return arrayPop(element, argumentLocals[0], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_reverse_")) {
			if (arguments.length != 1 || argumentLocals.length != 1 || (switch (output.type) {
				case Void: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array reverse signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_reverse_" + suffix)
				throw new InternalError('Wasm GC array reverse "$name" does not match its $element array');
			return arrayReverse(element, argumentLocals[0]);
		}
		if (StringTools.startsWith(name, "__array_resize_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case Void: false;
				default: true;
			}) || (switch (arguments[1].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array resize signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_resize_" + suffix)
				throw new InternalError('Wasm GC array resize "$name" does not match its $element array');
			return arrayResize(element, argumentLocals[0], argumentLocals[1]);
		}
		if (StringTools.startsWith(name, "__array_shift_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array shift signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_shift_" + suffix)
				throw new InternalError('Wasm GC array shift "$name" does not match its $element array');
			return arrayShift(element, argumentLocals[0], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_splice_")) {
			if (arguments.length != 3 || argumentLocals.length != 3)
				throw new InternalError('Invalid Wasm GC array splice signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				resultElement = requireArrayElement(output.type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_splice_" + suffix)
				throw new InternalError('Wasm GC array splice "$name" does not match its $element input array');
			if ((switch (arguments[1].type) {
				case I32: false;
				default: true;
			}) || (switch (arguments[2].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Wasm GC array splice "$name" requires I32 bounds, got ${Std.string(arguments[1].type)} and ${Std.string(arguments[2].type)}');
			return arraySplice(element, resultElement, argumentLocals[0], argumentLocals[1], argumentLocals[2],
				outputLocal);
		}
		if (StringTools.startsWith(name, "__array_remove_at_")) {
			if (arguments.length != 2 || argumentLocals.length != 2)
				throw new InternalError('Invalid Wasm GC array remove-at signature for "$name"');
			var element = requireArrayElement(arguments[0].type);
			if (name != "__array_remove_at_" + arrayNativeSuffix(element))
				throw new InternalError('Invalid Wasm GC array remove-at type for "$name"');
			return arrayRemoveAt(element, argumentLocals[0], argumentLocals[1]);
		}
		if (StringTools.startsWith(name, "__array_remove_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case Bool: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array remove signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_remove_" + suffix
				|| WasmGcTypePlan.typeKey(arguments[1].type) != WasmGcTypePlan.typeKey(IrTypeTools.valueType(element)))
				throw new InternalError('Wasm GC array remove "$name" does not match its $element array');
			return arrayRemove(element, argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_index_of_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array indexOf signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_index_of_" + suffix
				|| WasmGcTypePlan.typeKey(arguments[1].type) != WasmGcTypePlan.typeKey(IrTypeTools.valueType(element)))
				throw new InternalError('Wasm GC array indexOf "$name" does not match its $element array');
			return arrayIndexOf(element, argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_slice_")) {
			if (arguments.length != 3 || argumentLocals.length != 3)
				throw new InternalError('Invalid Wasm GC array slice signature for "$name"');
			var element = requireArrayElement(arguments[0].type),
				suffix = arrayNativeSuffix(element);
			if (name != "__array_slice_" + suffix
				|| WasmGcTypePlan.typeKey(requireArrayElement(output.type)) != WasmGcTypePlan.typeKey(element)
				|| (switch (arguments[1].type) {
					case I32: false;
					default: true;
				})
					|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Wasm GC array slice "$name" does not match its $element array');
			return arraySlice(element, argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		return UseDefault;
	}

	static function isNativePointerType(type:IrType):Bool
		return switch type {
			case Abstract("native_pointer"): true;
			case _: false;
		};

	function arrayIndexOf(element:IrType, arrayLocal:Int, valueLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = allocateLocal(I32),
			index = allocateLocal(I32),
			value = allocateLocal(valueType(element)),
			equal = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				I32Const(0),
				LocalSet(index),
				I32Const(-1),
				LocalSet(destination),
				Loop(null),
				LocalGet(index),
				LocalGet(length),
				I32LtS,
				If(null),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				LocalGet(index),
				plan.arrayElementGet(element),
				LocalSet(value)
			];
		body = body.concat(arrayValueEqual(element, value, valueLocal, equal));
		body = body.concat([
			LocalGet(equal),
			If(null),
			LocalGet(destination),
			I32Const(-1),
			I32Eq,
			If(null),
			LocalGet(index),
			LocalSet(destination),
			End,
			End,
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End
		]);
		return body;
	}

	function arrayValueEqual(element:IrType, left:Int, right:Int, destination:Int):Array<WasmInstruction> {
		if ((switch (element) {
			case Bytes: true;
			default: false;
		})) {
			var body:Array<WasmInstruction> = [
				LocalGet(left),
				LocalGet(right),
				RefEq,
				LocalSet(destination),
				LocalGet(destination),
				I32Eqz,
				If(null),
				LocalGet(left),
				RefIsNull,
				If(null),
				LocalGet(right),
				RefIsNull,
				LocalSet(destination),
				Else,
				LocalGet(right),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(destination),
				Else
			];
			body = body.concat(bytesEqual(destination, left, right));
			body = body.concat([End, End, End]);
			return body;
		}
		return switch valueType(element) {
			case F32: [LocalGet(left), LocalGet(right), F32Eq, LocalSet(destination)];
			case F64: [LocalGet(left), LocalGet(right), F64Eq, LocalSet(destination)];
			case I64: [LocalGet(left), LocalGet(right), I64Eq, LocalSet(destination)];
			case Ref({heap: Any}): [
				LocalGet(left), RefCast({nullable: true, heap: Eq}),
				LocalGet(right), RefCast({
					nullable: true,
					heap: Eq
				}),
				RefEq, LocalSet(destination)
			];
			case Ref(_): [LocalGet(left), LocalGet(right), RefEq, LocalSet(destination)];
			default: [LocalGet(left), LocalGet(right), I32Eq, LocalSet(destination)];
		};
	}

	function arraySlice(element:IrType, arrayLocal:Int, startArgument:Int, endArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = allocateLocal(I32),
			start = allocateLocal(I32),
			end = allocateLocal(I32),
			resultLength = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(startArgument),
				LocalSet(start),
				LocalGet(endArgument),
				LocalSet(end)
			];
		body = body.concat(normalizeSliceBound(start, length));
		body = body.concat(normalizeSliceBound(end, length));
		body = body.concat([
			LocalGet(end),
			LocalGet(start),
			I32LtS,
			If(null),
			LocalGet(start),
			LocalSet(end),
			End,
			LocalGet(end),
			LocalGet(start),
			I32Sub,
			LocalSet(resultLength),
			LocalGet(resultLength),
			ArrayNewDefault(storageType),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({
				nullable: false,
				heap: Type(storageType)
			}),
			LocalGet(start),
			LocalGet(resultLength),
			ArrayCopy(storageType, storageType),
			LocalGet(resultLength),
			LocalGet(storage),
			I32Const(plan.runtimeTypeIds.id(element)),
			StructNew(wrapperType),
			LocalSet(destination)
		]);
		return body;
	}

	function arrayCopy(element:IrType, arrayLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			length = allocateLocal(I32),
			start = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				I32Const(0),
				LocalSet(start)
			];
		return body.concat(arraySlice(element, arrayLocal, start, length, destination));
	}

	function arrayConcat(element:IrType, leftLocal:Int, rightLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			leftLength = allocateLocal(I32),
			rightLength = allocateLocal(I32),
			totalLength = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			body:Array<WasmInstruction> = [
				LocalGet(leftLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(leftLength),
				LocalGet(rightLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(rightLength),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32Add,
				LocalSet(totalLength),
				LocalGet(totalLength),
				ArrayNewDefault(storageType),
				LocalSet(storage),
				LocalGet(storage),
				I32Const(0),
				LocalGet(leftLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				I32Const(0),
				LocalGet(leftLength),
				ArrayCopy(storageType, storageType),
				LocalGet(storage),
				LocalGet(leftLength),
				LocalGet(rightLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				I32Const(0),
				LocalGet(rightLength),
				ArrayCopy(storageType, storageType),
				LocalGet(totalLength),
				LocalGet(storage),
				I32Const(plan.runtimeTypeIds.id(element)),
				StructNew(wrapperType),
				LocalSet(destination)
			];
		return body;
	}

	function arrayPop(element:IrType, arrayLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = allocateLocal(I32),
			newLength = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(length),
				I32Eqz,
				If(null)
			];
		body = body.concat(trapInstructions());
		body = body.concat([
			End,
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalSet(storage),
			LocalGet(length),
			I32Const(1),
			I32Sub,
			LocalSet(newLength),
			LocalGet(storage),
			LocalGet(newLength),
			plan.arrayElementGet(element),
			LocalSet(destination),
			LocalGet(storage),
			LocalGet(newLength)
		]);
		body = body.concat(zeroValue(element));
		body = body.concat([
			ArraySet(storageType),
			LocalGet(arrayLocal),
			LocalGet(newLength),
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
		return body;
	}

	function arrayReverse(element:IrType, arrayLocal:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = allocateLocal(I32),
			left = allocateLocal(I32),
			right = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			leftValue = allocateLocal(valueType(element)),
			rightValue = allocateLocal(valueType(element)),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				I32Const(0),
				LocalSet(left),
				LocalGet(length),
				I32Const(1),
				I32Sub,
				LocalSet(right),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				LocalSet(storage),
				Loop(null),
				LocalGet(left),
				LocalGet(right),
				I32LtS,
				If(null),
				LocalGet(storage),
				LocalGet(left),
				plan.arrayElementGet(element),
				LocalSet(leftValue),
				LocalGet(storage),
				LocalGet(right),
				plan.arrayElementGet(element),
				LocalSet(rightValue),
				LocalGet(storage),
				LocalGet(left),
				LocalGet(rightValue),
				ArraySet(storageType),
				LocalGet(storage),
				LocalGet(right),
				LocalGet(leftValue),
				ArraySet(storageType),
				LocalGet(left),
				I32Const(1),
				I32Add,
				LocalSet(left),
				LocalGet(right),
				I32Const(1),
				I32Sub,
				LocalSet(right),
				Br(1),
				End,
				End
			];
		return body;
	}

	function arrayUnshift(element:IrType, arrayLocal:Int, valueLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = allocateLocal(I32),
			requiredLength = allocateLocal(I32),
			capacity = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			newStorage = allocateLocal(Ref({nullable: false, heap: Type(storageType)})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				LocalSet(storage),
				LocalGet(length),
				I32Const(1),
				I32Add,
				LocalSet(requiredLength),
				LocalGet(storage),
				ArrayLen,
				LocalSet(capacity),
				LocalGet(capacity),
				LocalGet(requiredLength),
				I32LtS,
				If(null),
				LocalGet(capacity),
				I32Const(2),
				I32Mul,
				LocalSet(capacity),
				LocalGet(capacity),
				LocalGet(requiredLength),
				I32LtS,
				If(null),
				LocalGet(requiredLength),
				LocalSet(capacity),
				End,
				LocalGet(capacity),
				ArrayNewDefault(storageType),
				LocalSet(newStorage),
				LocalGet(newStorage),
				I32Const(0),
				LocalGet(storage),
				I32Const(0),
				LocalGet(length),
				ArrayCopy(storageType, storageType),
				LocalGet(newStorage),
				LocalSet(storage),
				End,
				LocalGet(storage),
				I32Const(1),
				LocalGet(storage),
				I32Const(0),
				LocalGet(length),
				ArrayCopy(storageType, storageType),
				LocalGet(storage),
				I32Const(0),
				LocalGet(valueLocal),
				ArraySet(storageType),
				LocalGet(arrayLocal),
				LocalGet(storage),
				StructSet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				LocalGet(arrayLocal),
				LocalGet(requiredLength),
				StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalGet(requiredLength),
				LocalSet(destination)
			];
		return body;
	}

	function arrayInsert(element:IrType, arrayLocal:Int, indexArgument:Int, valueLocal:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = allocateLocal(I32),
			index = allocateLocal(I32),
			start = allocateLocal(I32),
			requiredLength = allocateLocal(I32),
			capacity = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			newStorage = allocateLocal(Ref({nullable: false, heap: Type(storageType)})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(indexArgument),
				LocalSet(index),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				LocalSet(storage),
				LocalGet(index),
				I32Const(0),
				I32LtS,
				If(null),
				LocalGet(index),
				LocalGet(length),
				I32Add,
				LocalSet(index),
				End,
				LocalGet(index),
				I32Const(0),
				I32LtS,
				If(null),
				I32Const(0),
				LocalSet(index),
				End,
				LocalGet(length),
				LocalGet(index),
				I32LtS,
				If(null),
				LocalGet(length),
				LocalSet(index),
				End,
				LocalGet(index),
				LocalSet(start),
				LocalGet(length),
				I32Const(1),
				I32Add,
				LocalSet(requiredLength),
				LocalGet(storage),
				ArrayLen,
				LocalSet(capacity),
				LocalGet(capacity),
				LocalGet(requiredLength),
				I32LtS,
				If(null),
				LocalGet(capacity),
				I32Const(2),
				I32Mul,
				LocalSet(capacity),
				LocalGet(capacity),
				LocalGet(requiredLength),
				I32LtS,
				If(null),
				LocalGet(requiredLength),
				LocalSet(capacity),
				End,
				LocalGet(capacity),
				ArrayNewDefault(storageType),
				LocalSet(newStorage),
				LocalGet(newStorage),
				I32Const(0),
				LocalGet(storage),
				I32Const(0),
				LocalGet(length),
				ArrayCopy(storageType, storageType),
				LocalGet(newStorage),
				LocalSet(storage),
				End,
				LocalGet(length),
				LocalSet(index),
				Loop(null),
				LocalGet(start),
				LocalGet(index),
				I32LtS,
				If(null),
				LocalGet(index),
				I32Const(1),
				I32Sub,
				LocalSet(index),
				LocalGet(storage),
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalGet(storage),
				LocalGet(index),
				I32Const(1),
				ArrayCopy(storageType, storageType),
				Br(1),
				End,
				End,
				LocalGet(storage),
				LocalGet(index),
				LocalGet(valueLocal),
				ArraySet(storageType),
				LocalGet(arrayLocal),
				LocalGet(storage),
				StructSet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				LocalGet(arrayLocal),
				LocalGet(requiredLength),
				StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
			];
		return body;
	}

	function arrayResize(element:IrType, arrayLocal:Int, requestedLength:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = allocateLocal(I32),
			capacity = allocateLocal(I32),
			index = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			newStorage = allocateLocal(Ref({nullable: false, heap: Type(storageType)})),
			body:Array<WasmInstruction> = [LocalGet(requestedLength), I32Const(0), I32LtS, If(null)];
		body = body.concat(trapInstructions());
		body = body.concat([
			End,
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
			LocalSet(length),
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({
				nullable: false,
				heap: Type(storageType)
			}),
			LocalSet(storage),
			LocalGet(storage),
			ArrayLen,
			LocalSet(capacity),
			LocalGet(requestedLength),
			LocalGet(capacity),
			I32LeS,
			If(null),
			LocalGet(length),
			LocalGet(requestedLength),
			I32LtS,
			If(null),
			LocalGet(length),
			LocalSet(index),
			Loop(null),
			LocalGet(index),
			LocalGet(requestedLength),
			I32LtS,
			If(null),
			LocalGet(storage),
			LocalGet(index)
		]);
		body = body.concat(zeroValue(element));
		body = body.concat([
			ArraySet(storageType),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End,
			Else,
			LocalGet(requestedLength),
			LocalGet(length),
			I32LtS,
			If(null),
			LocalGet(requestedLength),
			LocalSet(index),
			Loop(null),
			LocalGet(index),
			LocalGet(length),
			I32LtS,
			If(null),
			LocalGet(storage),
			LocalGet(index)
		]);
		body = body.concat(zeroValue(element));
		body = body.concat([
			ArraySet(storageType),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End,
			End,
			End,
			Else,
			LocalGet(capacity),
			I32Const(2),
			I32Mul,
			LocalSet(capacity),
			LocalGet(capacity),
			LocalGet(requestedLength),
			I32LtS,
			If(null),
			LocalGet(requestedLength),
			LocalSet(capacity),
			End,
			LocalGet(capacity),
			ArrayNewDefault(storageType),
			LocalSet(newStorage),
			LocalGet(newStorage),
			I32Const(0),
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			ArrayCopy(storageType, storageType),
			LocalGet(arrayLocal),
			LocalGet(newStorage),
			StructSet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			End
		]);
		body = body.concat([
			LocalGet(arrayLocal),
			LocalGet(requestedLength),
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
		return body;
	}

	function arrayShift(element:IrType, arrayLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = allocateLocal(I32),
			newLength = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(length),
				I32Eqz,
				If(null)
			];
		body = body.concat(trapInstructions());
		body = body.concat([
			End,
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			plan.arrayElementGet(element),
			LocalSet(destination),
			LocalGet(length),
			I32Const(1),
			I32Sub,
			LocalSet(newLength),
			LocalGet(storage),
			I32Const(0),
			LocalGet(storage),
			I32Const(1),
			LocalGet(newLength),
			ArrayCopy(storageType, storageType),
			LocalGet(storage),
			LocalGet(newLength)
		]);
		body = body.concat(zeroValue(element));
		body = body.concat([
			ArraySet(storageType),
			LocalGet(arrayLocal),
			LocalGet(newLength),
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
		return body;
	}

	function arraySplice(element:IrType, resultElement:IrType, arrayLocal:Int, startArgument:Int, countArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			resultWrapperType = plan.arrayType(resultElement),
			resultStorageType = plan.arrayStorageType(resultElement),
			length = allocateLocal(I32),
			start = allocateLocal(I32),
			count = allocateLocal(I32),
			newLength = allocateLocal(I32),
			tailLength = allocateLocal(I32),
			index = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			removedStorage = allocateLocal(Ref({nullable: false, heap: Type(resultStorageType)})),
			removedArray = allocateLocal(Ref({nullable: false, heap: Type(resultWrapperType)})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(startArgument),
				LocalSet(start)
			];
		body = body.concat(normalizeSliceBound(start, length));
		body = body.concat([
			LocalGet(countArgument),
			LocalSet(count),
			LocalGet(count),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(count),
			End,
			LocalGet(length),
			LocalGet(start),
			I32Sub,
			LocalSet(tailLength),
			LocalGet(tailLength),
			LocalGet(count),
			I32LtS,
			If(null),
			LocalGet(tailLength),
			LocalSet(count),
			End,
			LocalGet(length),
			LocalGet(count),
			I32Sub,
			LocalSet(newLength),
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({
				nullable: false,
				heap: Type(storageType)
			}),
			LocalSet(storage),
			LocalGet(count),
			ArrayNewDefault(resultStorageType),
			LocalSet(removedStorage),
			LocalGet(count),
			LocalGet(removedStorage),
			I32Const(plan.runtimeTypeIds.id(resultElement)),
			StructNew(resultWrapperType),
			LocalSet(removedArray),
			LocalGet(removedStorage),
			I32Const(0),
			LocalGet(storage),
			LocalGet(start),
			LocalGet(count),
			ArrayCopy(resultStorageType, storageType),
			LocalGet(length),
			LocalGet(start),
			I32Sub,
			LocalGet(count),
			I32Sub,
			LocalSet(tailLength),
			LocalGet(storage),
			LocalGet(start),
			LocalGet(storage),
			LocalGet(start),
			LocalGet(count),
			I32Add,
			LocalGet(tailLength),
			ArrayCopy(storageType, storageType),
			LocalGet(newLength),
			LocalSet(index),
			Loop(null),
			LocalGet(index),
			LocalGet(length),
			I32LtS,
			If(null),
			LocalGet(storage),
			LocalGet(index)
		]);
		body = body.concat(zeroValue(element));
		body = body.concat([
			ArraySet(storageType),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End,
			LocalGet(arrayLocal),
			LocalGet(newLength),
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
			LocalGet(removedArray),
			LocalSet(destination)
		]);
		return body;
	}

	function arrayRemoveAt(element:IrType, arrayLocal:Int, index:Int):Array<WasmInstruction> {
		var wrapper = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			storage = allocateLocal(Ref({nullable: false, heap: Type(storageType)})),
			newLength = allocateLocal(I32),
			body = checkedIndex(index, arrayLocal, wrapper);
		body = body.concat([
			LocalGet(arrayLocal),
			StructGet(wrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalSet(storage),
			LocalGet(arrayLocal),
			StructGet(wrapper, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32Const(1),
			I32Sub,
			LocalSet(newLength),
			LocalGet(storage),
			LocalGet(index),
			LocalGet(storage),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalGet(newLength),
			LocalGet(index),
			I32Sub,
			ArrayCopy(storageType, storageType),
			LocalGet(storage),
			LocalGet(newLength)
		]);
		body = body.concat(zeroValue(element));
		return body.concat([
			ArraySet(storageType),
			LocalGet(arrayLocal),
			LocalGet(newLength),
			StructSet(wrapper, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
	}

	function arrayRemove(element:IrType, arrayLocal:Int, valueLocal:Int, destination:Int):Array<WasmInstruction> {
		var index = allocateLocal(I32),
			count = allocateLocal(I32),
			removedArray = allocateLocal(Ref({nullable: false, heap: Type(plan.arrayType(element))})),
			body = arrayIndexOf(element, arrayLocal, valueLocal, index);
		body = body.concat([
			LocalGet(index),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(destination),
			Else,
			I32Const(1),
			LocalSet(count)
		]);
		body = body.concat(arraySplice(element, element, arrayLocal, index, count, removedArray));
		body = body.concat([I32Const(1), LocalSet(destination), End]);
		return body;
	}

	function normalizeSliceBound(bound:Int, length:Int):Array<WasmInstruction>
		return [
			LocalGet(bound),
			I32Const(0),
			I32LtS,
			If(null),
			LocalGet(bound),
			LocalGet(length),
			I32Add,
			LocalSet(bound),
			End,
			LocalGet(bound),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(bound),
			Else,
			LocalGet(length),
			LocalGet(bound),
			I32LtS,
			If(null),
			LocalGet(length),
			LocalSet(bound),
			End,
			End
		];

	public function arrayGet(array:IrValue, index:IrValue, destination:Int, arrayLocal:Int,
			indexLocal:Int):WasmLoweringResult {
		var element = requireArrayElement(array.type),
			wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element);
		var body:Array<WasmInstruction> = checkedIndex(indexLocal, arrayLocal, wrapperType);
		body = body.concat([
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalGet(indexLocal),
			plan.arrayElementGet(element),
			LocalSet(destination)
		]);
		return body;
	}

	/** A write stays inside the array, as a read does (ADR 0031): the same checked index. */
	public function arraySet(array:IrValue, index:IrValue, value:IrValue, arrayLocal:Int, indexLocal:Int,
			valueLocal:Int):WasmLoweringResult {
		var element = requireArrayElement(array.type),
			wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element);
		return checkedIndex(indexLocal, arrayLocal, wrapperType).concat([
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalGet(indexLocal),
			LocalGet(valueLocal),
			ArraySet(storageType)
		]);
	}

	/**
	 * Stores `valueLocal` at `lengthLocal`, the array's length, and lengthens the array by one: push, the one write past the
	 * end. Full storage is replaced by one of twice the capacity, at least one element.
	 */
	function arrayAppend(element:IrType, arrayLocal:Int, lengthLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			storageLocal = arrayStorageLocal(element),
			capacity = arrayCapacity(),
			storage:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(storageType)})
			];
		return storage.concat([
			ArrayLen,
			LocalGet(lengthLocal),
			I32LeU,
			If(null),
			LocalGet(lengthLocal),
			I32Const(2),
			I32Mul,
			LocalSet(capacity),
			LocalGet(capacity),
			I32Eqz,
			If(null),
			I32Const(1),
			LocalSet(capacity),
			End,
			LocalGet(capacity),
			ArrayNewDefault(storageType),
			LocalSet(storageLocal),
			LocalGet(storageLocal),
			I32Const(0)
		]).concat(storage).concat([
			I32Const(0),
			LocalGet(lengthLocal),
			ArrayCopy(storageType, storageType),
			LocalGet(arrayLocal),
			LocalGet(storageLocal),
			StructSet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			End
		]).concat(storage).concat([
			LocalGet(lengthLocal),
			LocalGet(valueLocal),
			ArraySet(storageType),
			LocalGet(arrayLocal),
			LocalGet(lengthLocal),
			I32Const(1),
			I32Add,
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
	}

	function arrayStorageLocal(element:IrType):Int {
		var context = functionState(),
			key = WasmGcTypePlan.typeKey(element),
			local = context.arrayStorageLocals.get(key);
		if (local == null) {
			local = allocateLocal(Ref({nullable: false, heap: Type(plan.arrayStorageType(element))}));
			context.arrayStorageLocals.set(key, local);
		}
		return local;
	}

	function arrayCapacity():Int {
		var context = functionState();
		if (context.arrayCapacityLocal == null)
			context.arrayCapacityLocal = allocateLocal(I32);
		return context.arrayCapacityLocal;
	}

	public function arraySize(array:IrValue, destination:Int, arrayLocal:Int):WasmLoweringResult {
		var element = requireArrayElement(array.type),
			wrapperType = plan.arrayType(element);
		return [
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
			LocalSet(destination)
		];
	}

	public function iteratorNew(array:IrValue, destination:Int, arrayLocal:Int):WasmLoweringResult {
		var element = requireArrayElement(array.type),
			iteratorType = plan.iteratorType(element);
		return [
			LocalGet(arrayLocal),
			I32Const(0),
			StructNew(iteratorType),
			LocalSet(destination)
		];
	}

	public function valueIteratorArray(iterator:IrValue, destination:Int, iteratorLocal:Int):Array<WasmInstruction> {
		var iteratorType = plan.iteratorType(requireIteratorElement(iterator.type));
		return [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex()),
			LocalSet(destination)
		];
	}

	public function valueIteratorAdvance(iterator:IrValue, destination:Int, iteratorLocal:Int):Array<WasmInstruction> {
		var element = requireIteratorElement(iterator.type),
			iteratorType = plan.iteratorType(element),
			arrayType = plan.arrayType(element),
			position = WasmGcTypePlan.iteratorPositionFieldIndex();
		var body:Array<WasmInstruction> = [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, position),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex()),
			StructGet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32LtS,
			If(null),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, position),
			LocalSet(destination),
			LocalGet(iteratorLocal),
			LocalGet(destination),
			I32Const(1),
			I32Add,
			StructSet(iteratorType, position),
			Else
		];
		body = body.concat(trapInstructions());
		body.push(End);
		return body;
	}

	public function iteratorHasNext(iterator:IrValue, destination:Int, iteratorLocal:Int):WasmLoweringResult {
		var element = requireIteratorElement(iterator.type),
			iteratorType = plan.iteratorType(element),
			arrayType = plan.arrayType(element);
		return [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex()),
			StructGet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32LtS,
			LocalSet(destination)
		];
	}

	public function iteratorNext(iterator:IrValue, output:IrValue, destination:Int,
			iteratorLocal:Int):WasmLoweringResult {
		var element = requireIteratorElement(iterator.type),
			iteratorType = plan.iteratorType(element),
			arrayType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element);
		var body:Array<WasmInstruction> = [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex()),
			StructGet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32LtS,
			If(null),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex())
		];
		// Dynamic iterators may walk storage of any element type; read it like Array<Dynamic>.
		var readAny = (switch (element) {
			case Dyn: true;
			default: false;
		}) ? gc.functions.get("__array_get_any") : null;
		body = body.concat(readAny != null ? [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			Call(readAny)
		] : [
			StructGet(arrayType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({
				nullable: false,
				heap: Type(storageType)
			}),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			plan.arrayElementGet(element)
		]);
		body = body.concat([
			LocalSet(destination),
			LocalGet(iteratorLocal),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			I32Const(1),
			I32Add,
			StructSet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			Else
		]);
		body = body.concat(trapInstructions());
		body.push(End);
		return body;
	}

	public function makeEnum(typeName:String, constructor:Int, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		if (arguments.length == 0) {
			var global = gc.enumCaseGlobal(typeName, constructor);
			return [
				GlobalGet(global),
				RefIsNull,
				If(null),
				I32Const(constructor),
				StructNew(plan.enumConstructorType(typeName, constructor)),
				GlobalSet(global),
				End,
				GlobalGet(global),
				LocalSet(destination)
			];
		}
		var body:Array<WasmInstruction> = [I32Const(constructor)];
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body.push(StructNew(plan.enumConstructorType(typeName, constructor)));
		body.push(LocalSet(destination));
		return body;
	}

	public function enumIndex(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult {
		var typeName = requireEnumName(value.type);
		return [
			LocalGet(valueLocal),
			StructGet(plan.enumType(typeName), 0),
			LocalSet(destination)
		];
	}

	public function enumField(value:IrValue, constructor:Int, field:Int, destination:Int,
			valueLocal:Int):WasmLoweringResult {
		var typeName = requireEnumName(value.type),
			constructorType = plan.enumConstructorType(typeName, constructor),
			fieldIndex = plan.enumFieldIndex(typeName, constructor, field);
		return [
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(constructorType)}),
			StructGet(constructorType, fieldIndex),
			LocalSet(destination)
		];
	}

	public function staticClosure(name:String, type:IrType, tableSlots:Map<String, Int>,
			destination:Int):WasmLoweringResult {
		// The receiver-query intrinsic compares the known target slot and never reads its marker operand.
		if (gc.closureProbeTargets.exists(name))
			return [RefNull(Type(plan.closureTypeIndex)), LocalSet(destination)];
		var tableSlot = tableSlots.get(name);
		if (tableSlot == null)
			throw new InternalError('Wasm GC closure target "$name" has no stable table slot');
		if (StringTools.startsWith(name, "$value-array:bridge:")) {
			var global = gc.valueArrayBridgeGlobal(name);
			return [
				GlobalGet(global),
				RefIsNull,
				If(null),
				I32Const(tableSlot * 2 + 1),
				RefNull(Any),
				I32Const(WasmGcClosureAdapters.signatureId(plan, type)),
				StructNew(plan.closureTypeIndex),
				GlobalSet(global),
				End,
				GlobalGet(global),
				LocalSet(destination)
			];
		}
		return [
			I32Const(tableSlot * 2 + 1),
			RefNull(Any),
			I32Const(WasmGcClosureAdapters.signatureId(plan, type)),
			StructNew(plan.closureTypeIndex),
			LocalSet(destination)
		];
	}

	public function instanceClosure(name:String, type:IrType, tableSlots:Map<String, Int>, receiverLocal:Int,
			destination:Int):WasmLoweringResult {
		var tableSlot = tableSlots.get(WasmGcModuleBuilder.gcClosureThunkName(name));
		if (tableSlot == null)
			throw new InternalError('Wasm GC instance closure target "$name" has no stable table slot');
		return [
			I32Const(tableSlot * 2),
			LocalGet(receiverLocal),
			I32Const(name == WasmDynamicCalls.VARARGS_TARGET ? -1 : WasmGcClosureAdapters.signatureId(plan, type)),
			StructNew(plan.closureTypeIndex),
			LocalSet(destination)
		];
	}

	public function callClosure(staticType:Int, instanceType:Null<Int>, arguments:Array<IrValue>, closureLocal:Int,
			destination:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		var body:Array<WasmInstruction> = [];
		if (instanceType == null) {
			for (local in argumentLocals)
				body.push(LocalGet(local));
			body = body.concat([
				LocalGet(closureLocal),
				StructGet(plan.closureTypeIndex, 0),
				I32Const(1),
				I32ShrU,
				CallIndirect(staticType)
			]);
			if (destination >= 0)
				body.push(LocalSet(destination));
			return body;
		}
		body = body.concat([
			LocalGet(closureLocal),
			StructGet(plan.closureTypeIndex, 0),
			I32Const(1),
			I32And,
			If(null)
		]);
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body = body.concat([
			LocalGet(closureLocal),
			StructGet(plan.closureTypeIndex, 0),
			I32Const(1),
			I32ShrU,
			CallIndirect(staticType)
		]);
		if (destination >= 0)
			body.push(LocalSet(destination));
		body.push(Else);
		body.push(LocalGet(closureLocal));
		body.push(StructGet(plan.closureTypeIndex, 1));
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body = body.concat([
			LocalGet(closureLocal),
			StructGet(plan.closureTypeIndex, 0),
			I32Const(1),
			I32ShrU,
			CallIndirect(instanceType)
		]);
		if (destination >= 0)
			body.push(LocalSet(destination));
		body.push(End);
		return body;
	}

	/** Traps unless the index is in range; a length is never negative, so one unsigned compare also rejects a negative index. */
	function checkedIndex(indexLocal:Int, arrayLocal:Int, wrapperType:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [
			LocalGet(indexLocal),
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32LtU,
			I32Eqz,
			If(null)
		];
		body = body.concat(trapInstructions());
		body.push(End);
		return body;
	}

	function trapInstructions():Array<WasmInstruction> {
		var exceptionTag = functionState().exceptionTag;
		return exceptionTag == null ? [Unreachable] : [RefNull(Any), Throw(exceptionTag)];
	}

	function bytesAlloc(lengthLocal:Int, destination:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(lengthLocal), I32Const(0), I32LtS, If(null)];
		body = body.concat(trapInstructions());
		body = body.concat([
			End,
			LocalGet(lengthLocal),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			I32Const(0),
			LocalGet(lengthLocal),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function bytesFromString(stringLocal:Int, destination:Int):Array<WasmInstruction> {
		var length = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		return [
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(length),
			LocalGet(length),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(length),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		];
	}

	function managedBytesFromUtf8String(stringLocal:Int, destination:Int):Array<WasmInstruction> {
		var length = allocateLocal(I32),
			size = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		return [
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(length),
			LocalGet(length),
			I32Const(1),
			I32Add,
			LocalSet(size),
			LocalGet(size),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(length),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			LocalGet(length),
			I32Const(0),
			ArraySet(plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(size),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		];
	}

	function managedByteGet(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction> {
		var body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 1);
		body = body.concat([
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(indexLocal),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function managedByteSet(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 1);
		body = body.concat([
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(indexLocal),
			I32Add,
			LocalGet(valueLocal),
			ArraySet(plan.byteArrayTypeIndex)
		]);
		return body;
	}

	function managedByteGetI32(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 4);
		for (byteIndex in 0...4) {
			body = body.concat([
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(indexLocal),
				I32Add,
				I32Const(byteIndex),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex)
			]);
			if (byteIndex > 0)
				body = body.concat([I32Const(byteIndex * 8), I32Shl]);
			if (byteIndex > 0)
				body.push(I32Or);
		}
		body.push(LocalSet(destination));
		return body;
	}

	function managedByteSetI32(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 4);
		for (byteIndex in 0...4) {
			body = body.concat([
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(indexLocal),
				I32Add,
				I32Const(byteIndex),
				I32Add,
				LocalGet(valueLocal)
			]);
			if (byteIndex > 0)
				body = body.concat([I32Const(byteIndex * 8), I32ShrU]);
			body.push(ArraySet(plan.byteArrayTypeIndex));
		}
		return body;
	}

	function managedByteGetI64(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction> {
		var low = allocateLocal(I32),
			high = allocateLocal(I32),
			highOffset = allocateLocal(I32),
			body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 8);
		body = body.concat(managedByteGetI32(bytesLocal, indexLocal, low));
		body = body.concat([LocalGet(indexLocal), I32Const(4), I32Add, LocalSet(highOffset)]);
		body = body.concat(managedByteGetI32(bytesLocal, highOffset, high));
		body = body.concat([
			LocalGet(low),
			I64ExtendI32U,
			LocalGet(high),
			I64ExtendI32U,
			I64Const(32),
			I64Shl,
			I64Or,
			LocalSet(destination)
		]);
		return body;
	}

	function managedByteSetI64(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var low = allocateLocal(I32),
			high = allocateLocal(I32),
			highOffset = allocateLocal(I32),
			body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 8);
		body = body.concat([
			LocalGet(valueLocal),
			I32WrapI64,
			LocalSet(low),
			LocalGet(valueLocal),
			I64Const(32),
			I64ShrU,
			I32WrapI64,
			LocalSet(high),
			LocalGet(indexLocal),
			I32Const(4),
			I32Add,
			LocalSet(highOffset)
		]);
		body = body.concat(managedByteSetI32(bytesLocal, indexLocal, low));
		body = body.concat(managedByteSetI32(bytesLocal, highOffset, high));
		return body;
	}

	function managedBytesView(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int,
			destination:Int):Array<WasmInstruction> {
		var body = checkedByteRange(plan.managedBytesTypeIndex, bytesLocal, offsetLocal, lengthLocal);
		body = body.concat([
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(offsetLocal),
			I32Add,
			LocalGet(lengthLocal),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function managedBytesSub(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int, destination:Int):Array<WasmInstruction> {
		var body = checkedByteRange(plan.managedBytesTypeIndex, bytesLocal, offsetLocal, lengthLocal),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		body = body.concat([
			LocalGet(lengthLocal),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(offsetLocal),
			I32Add,
			LocalGet(lengthLocal),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(lengthLocal),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function managedBytesCopy(destinationLocal:Int, destinationOffsetLocal:Int, sourceLocal:Int,
			lengthLocal:Int):Array<WasmInstruction> {
		var sourceOffsetLocal = allocateLocal(I32),
			body = checkedByteRange(plan.managedBytesTypeIndex, destinationLocal, destinationOffsetLocal, lengthLocal);
		body.push(I32Const(0));
		body.push(LocalSet(sourceOffsetLocal));
		body = body.concat(checkedByteRange(plan.managedBytesTypeIndex, sourceLocal, sourceOffsetLocal, lengthLocal));
		body = body.concat([
			LocalGet(destinationLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(destinationLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(destinationOffsetLocal),
			I32Add,
			LocalGet(sourceLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(sourceLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(sourceOffsetLocal),
			I32Add,
			LocalGet(lengthLocal),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex)
		]);
		return body;
	}

	function managedBytesCopyPointer(bytesLocal:Int, pointerOffsetLocal:Int, lengthOffsetLocal:Int,
			destination:Int):Array<WasmInstruction> {
		var pointer = allocateLocal(I32),
			length = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			index = allocateLocal(I32),
			body = managedByteGetI32(bytesLocal, pointerOffsetLocal, pointer);
		body = body.concat(managedByteGetI32(bytesLocal, lengthOffsetLocal, length));
		body = body.concat([LocalGet(length), I32Const(0), I32LtS, If(null)]);
		body = body.concat(trapInstructions());
		body = body.concat([
			End,
			LocalGet(length),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			I32Const(0),
			LocalSet(index),
			Block(null),
			Loop(null),
			LocalGet(index),
			LocalGet(length),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(storage),
			LocalGet(index),
			LocalGet(pointer),
			LocalGet(index),
			I32Add,
			I32Load8U(0),
			ArraySet(plan.byteArrayTypeIndex),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(0),
			End,
			End,
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function managedBytesCompare(leftLocal:Int, rightLocal:Int, destination:Int):Array<WasmInstruction> {
		var leftLength = allocateLocal(I32),
			rightLength = allocateLocal(I32),
			index = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 2),
				LocalSet(leftLength),
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 2),
				LocalSet(rightLength),
				I32Const(0),
				LocalSet(destination),
				I32Const(0),
				LocalSet(index),
				Block(null),
				Loop(null),
				LocalGet(index),
				LocalGet(leftLength),
				I32LtS,
				I32Eqz,
				LocalGet(index),
				LocalGet(rightLength),
				I32LtS,
				I32Eqz,
				I32Or,
				BrIf(1),
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I32LtS,
				If(null),
				I32Const(-1),
				LocalSet(destination),
				Br(2),
				End,
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I32LtS,
				If(null),
				I32Const(1),
				LocalSet(destination),
				Br(2),
				End,
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalSet(index),
				Br(0),
				End,
				End
			];
		body = body.concat([
			LocalGet(destination),
			I32Eqz,
			If(null),
			LocalGet(leftLength),
			LocalGet(rightLength),
			I32LtS,
			If(null),
			I32Const(-1),
			LocalSet(destination),
			Else,
			LocalGet(rightLength),
			LocalGet(leftLength),
			I32LtS,
			If(null),
			I32Const(1),
			LocalSet(destination),
			End,
			End,
			End
		]);
		return body;
	}

	function managedBytesToString(bytesLocal:Int, destination:Int):Array<WasmInstruction> {
		var length = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		return [
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			LocalSet(length),
			LocalGet(length),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(length),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			I32Const(0),
			StructNew(plan.bytesTypeIndex),
			LocalSet(destination)
		].concat(countUnits(destination));
	}

	/** A string of `length` zero bytes; an ASCII string counts as many UTF-16 units as bytes. */
	function asciiString(lengthLocal:Int, destination:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(lengthLocal), I32Const(0), I32LtS, If(null)];
		body = body.concat(trapInstructions());
		return body.concat([
			End,
			LocalGet(lengthLocal),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			I32Const(0),
			LocalGet(lengthLocal),
			LocalGet(lengthLocal),
			StructNew(plan.bytesTypeIndex),
			LocalSet(destination)
		]);
	}

	function managedBytesGetString(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int,
			destination:Int):Array<WasmInstruction> {
		var body = checkedByteRange(plan.managedBytesTypeIndex, bytesLocal, offsetLocal, lengthLocal),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		body = body.concat([
			LocalGet(lengthLocal),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(offsetLocal),
			I32Add,
			LocalGet(lengthLocal),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(lengthLocal),
			I32Const(0),
			StructNew(plan.bytesTypeIndex),
			LocalSet(destination)
		]).concat(countUnits(destination));
		return body;
	}

	function checkedByteRange(wrapperType:Int, bytesLocal:Int, offsetLocal:Int,
			lengthLocal:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(offsetLocal), I32Const(0), I32LtS, If(null)];
		body = body.concat(trapInstructions());
		body = body.concat([End, LocalGet(lengthLocal), I32Const(0), I32LtS, If(null)]);
		body = body.concat(trapInstructions());
		body = body.concat([
			End,
			LocalGet(bytesLocal),
			StructGet(wrapperType, 2),
			LocalGet(lengthLocal),
			I32LtS,
			If(null)
		]);
		body = body.concat(trapInstructions());
		body = body.concat([
			End,
			LocalGet(bytesLocal),
			StructGet(wrapperType, 2),
			LocalGet(lengthLocal),
			I32Sub,
			LocalGet(offsetLocal),
			I32LtS,
			If(null)
		]);
		body = body.concat(trapInstructions());
		body.push(End);
		return body;
	}

	/** Pushes whether `width` bytes at `indexLocal` are outside the bytes. */
	function byteIndexOutside(bytesLocal:Int, indexLocal:Int, width:Int):Array<WasmInstruction>
		return [
			LocalGet(indexLocal),
			I32Const(0),
			I32LtS,
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			I32Const(width),
			I32Sub,
			LocalGet(indexLocal),
			I32LtS,
			I32Or
		];

	/** Pushes whether `lengthLocal` bytes at `offsetLocal` are outside the bytes. */
	function byteRangeOutside(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(offsetLocal),
			I32Const(0),
			I32LtS,
			LocalGet(lengthLocal),
			I32Const(0),
			I32LtS,
			I32Or,
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			LocalGet(offsetLocal),
			I32Sub,
			LocalGet(lengthLocal),
			I32LtS,
			I32Or
		];

	/** `body` when `width` bytes at `indexLocal` are inside the bytes, else `outside` into `destination`: Haxe's Bytes read 0 there. */
	function insideBytes(bytesLocal:Int, indexLocal:Int, width:Int, body:Array<WasmInstruction>,
			outside:WasmInstruction,
			destination:Int):Array<WasmInstruction>
		return byteIndexOutside(bytesLocal, indexLocal, width).concat([If(null), outside, LocalSet(destination), Else])
			.concat(body).concat([End]);

	/**
	 * A write of `width` bytes at `indexLocal`: an HXI accessor's traps outside the bytes; a Bytes writer's stores nothing there and
	 * sets `destination` to whether it stored, for the caller to throw Haxe's OutsideBounds.
	 */
	function checkedWrite(trapping:Bool, bytesLocal:Int, indexLocal:Int, width:Int, body:Array<WasmInstruction>,
			destination:Int):Array<WasmInstruction>
		return trapping ? body : insideBytes(bytesLocal, indexLocal, width, body.concat([
			I32Const(1),
			LocalSet(destination)
		]),
			I32Const(0), destination);

	function checkedByteIndex(wrapperType:Int, bytesLocal:Int, indexLocal:Int, width:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(indexLocal), I32Const(0), I32LtS, If(null)];
		body = body.concat(trapInstructions());
		body = body.concat([
			End,
			LocalGet(bytesLocal),
			StructGet(wrapperType, 2),
			I32Const(width),
			I32LtS,
			If(null)
		]);
		body = body.concat(trapInstructions());
		body = body.concat([
			End,
			LocalGet(bytesLocal),
			StructGet(wrapperType, 2),
			I32Const(width),
			I32Sub,
			LocalGet(indexLocal),
			I32LtS,
			If(null)
		]);
		body = body.concat(trapInstructions());
		body.push(End);
		return body;
	}

	function stringCharCodeAt(output:IrValue, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		if ((switch (output.type) {
			case I32: false;
			default: true;
		})
			|| arguments.length != 2
			|| argumentLocals.length != 2
			|| (switch (arguments[0].type) {
			case Bytes: false;
			default: true;
		})
			|| (switch (arguments[1].type) {
			case I32: false;
			default: true;
		}))
			throw new InternalError("Invalid Wasm GC string charCodeAt signature");
		return compiler.backend.wasm.WasmUtf16Strings.charCodeAt(utf8String(argumentLocals[0]),
			() -> allocateLocal(I32),
			argumentLocals[1], destination);
	}

	/** The string in local `source` for WasmUtf16Strings, with the count of UTF-16 units its last field holds. */
	function utf8String(source:Int):compiler.backend.wasm.WasmUtf16Strings.Utf8String
		return {
			byteLength: stringByteLength(source),
			byteAt: index -> stringByteAt(source, index),
			units: [LocalGet(source), StructGet(plan.bytesTypeIndex, 3)]
		};

	/**
	 * Sets the count of UTF-16 units of the string just made in local `target`: its byte length when it is part of
	 * `asciiSource` and that string is ASCII, else counted from its bytes.
	 */
	function countUnits(target:Int, ?asciiSource:Int):Array<WasmInstruction> {
		var units = allocateLocal(I32),
			body = compiler.backend.wasm.WasmUtf16Strings.count(stringByteLength(target),
				index -> stringByteAt(target, index), () -> allocateLocal(I32), units);
		if (asciiSource != null)
			body = [
				LocalGet(asciiSource),
				StructGet(plan.bytesTypeIndex, 3),
				LocalGet(asciiSource),
				StructGet(plan.bytesTypeIndex, 2),
				I32Eq,
				If(null)
			].concat(stringByteLength(target)).concat([
				LocalSet(units),
				Else
			]).concat(body).concat([End]);
		return body.concat([LocalGet(target), LocalGet(units), StructSet(plan.bytesTypeIndex, 3)]);
	}

	function stringByteLength(source:Int):Array<WasmInstruction>
		return [LocalGet(source), StructGet(plan.bytesTypeIndex, 2)];

	function stringByteAt(source:Int, index:Int):Array<WasmInstruction>
		return [
			LocalGet(source),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(source),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(index),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex)
		];

	function stringFromCharCode(output:IrValue, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		if ((switch (output.type) {
			case Bytes: false;
			default: true;
		}) || arguments.length != 1 || argumentLocals.length != 1 || (switch (arguments[0].type) {
			case I32: false;
			default: true;
		}))
			throw new InternalError("Invalid Wasm GC string fromCharCode signature");
		var code = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			body:Array<WasmInstruction> = [
				LocalGet(argumentLocals[0]),
				I32Const(255),
				I32And,
				LocalTee(code),
				I32Eqz,
				If(null),
				I32Const(0),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				I32Const(0),
				I32Const(0),
				I32Const(0),
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination),
				Else,
				I32Const(1),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalTee(storage),
				I32Const(0),
				LocalGet(code),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(storage),
				I32Const(0),
				I32Const(1),
				I32Const(1),
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination),
				End
			];
		return body;
	}

	function stringCharAt(output:IrValue, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		if ((switch (output.type) {
			case Bytes: false;
			default: true;
		})
			|| arguments.length != 2
			|| argumentLocals.length != 2
			|| (switch (arguments[0].type) {
			case Bytes: false;
			default: true;
		})
			|| (switch (arguments[1].type) {
			case I32: false;
			default: true;
		}))
			throw new InternalError("Invalid Wasm GC string charAt signature");
		var valueLocal = argumentLocals[0],
			indexLocal = argumentLocals[1],
			valueLength = allocateLocal(I32),
			start = allocateLocal(I32),
			end = allocateLocal(I32),
			body:Array<WasmInstruction> = compiler.backend.wasm.WasmUtf16Strings.length(utf8String(valueLocal),
				() -> allocateLocal(I32), valueLength)
				.concat([
					I32Const(0),
					LocalSet(start),
					I32Const(0),
					LocalSet(end),
					LocalGet(indexLocal),
					I32Const(0),
					I32LtS,
					I32Eqz,
					LocalGet(indexLocal),
					LocalGet(valueLength),
					I32LtS,
					I32And,
					If(null),
					LocalGet(indexLocal),
					LocalSet(start),
					LocalGet(indexLocal),
					I32Const(1),
					I32Add,
					LocalSet(end),
					End
				]);
		return body.concat(stringSubstring(valueLocal, start, end, destination));
	}

	function stringConcat(output:IrValue, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		if ((switch (output.type) {
			case Bytes: false;
			default: true;
		})
			|| arguments.length != 2
			|| argumentLocals.length != 2
			|| (switch (arguments[0].type) {
			case Bytes: false;
			default: true;
		})
			|| (switch (arguments[1].type) {
			case Bytes: false;
			default: true;
		}))
			throw new InternalError("Invalid Wasm GC string concatenation signature");
		return concatStrings(argumentLocals[0], argumentLocals[1], destination);
	}

	/** Concatenates two strings; a null operand is written as "null", as Haxe does. The operand locals are left as they are. */
	function concatStrings(leftOperand:Int, rightOperand:Int, destination:Int):Array<WasmInstruction> {
		var leftLocal = allocateLocal(Ref({nullable: true, heap: Type(plan.bytesTypeIndex)})),
			rightLocal = allocateLocal(Ref({nullable: true, heap: Type(plan.bytesTypeIndex)})),
			operands:Array<WasmInstruction> = [];
		for (pair in [
			{operand: leftOperand, local: leftLocal},
			{operand: rightOperand, local: rightLocal}
		]) {
			operands = operands.concat([
				LocalGet(pair.operand),
				LocalSet(pair.local),
				LocalGet(pair.local),
				RefIsNull,
				If(null)
			]);
			operands = operands.concat(stringLiteral("null", pair.local));
			operands.push(End);
		}
		var leftLength = allocateLocal(I32),
			rightLength = allocateLocal(I32),
			totalLength = allocateLocal(I32),
			storage = allocateLocal(Ref({
				nullable: false,
				heap: Type(plan.byteArrayTypeIndex)
			})),
			body:Array<WasmInstruction> = [
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(leftLength),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(rightLength),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32Add,
				LocalTee(totalLength),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage),
				LocalGet(storage),
				I32Const(0),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(leftLength),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
				LocalGet(storage),
				LocalGet(leftLength),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(rightLength),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
				LocalGet(storage),
				I32Const(0),
				LocalGet(totalLength),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 3),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 3),
				I32Add,
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination)
			];
		return operands.concat(body);
	}

	function stringSplit(sourceLocal:Int, separatorLocal:Int, destination:Int):Array<WasmInstruction> {
		var arrayType = plan.arrayType(Bytes),
			arrayStorage = plan.arrayStorageType(Bytes),
			sourceLength = allocateLocal(I32),
			separatorLength = allocateLocal(I32),
			sourceStorage = allocateLocal(Ref({
				nullable: false,
				heap: Type(plan.byteArrayTypeIndex)
			})),
			separatorStorage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			result = allocateLocal(valueType(Array(Bytes))),
			capacity = allocateLocal(I32),
			count = allocateLocal(I32),
			scan = allocateLocal(I32),
			start = allocateLocal(I32),
			separatorIndex = allocateLocal(I32),
			step = allocateLocal(I32),
			firstByte = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(sourceLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(sourceLength),
				LocalGet(separatorLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(separatorLength),
				LocalGet(sourceLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalSet(sourceStorage),
				LocalGet(separatorLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalSet(separatorStorage),
				LocalGet(sourceLength),
				I32Const(1),
				I32Add,
				LocalSet(capacity),
				I32Const(0),
				LocalGet(capacity),
				ArrayNewDefault(arrayStorage),
				I32Const(plan.runtimeTypeIds.id(Bytes)),
				StructNew(arrayType),
				LocalSet(result),
				I32Const(0),
				LocalSet(count),
				I32Const(0),
				LocalSet(scan),
				I32Const(0),
				LocalSet(start),
				LocalGet(separatorLength),
				I32Eqz,
				If(null),
				Block(null),
				Loop(null),
				LocalGet(scan),
				LocalGet(sourceLength),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(sourceStorage),
				LocalGet(sourceLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(scan),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalTee(firstByte),
				I32Const(240),
				I32LtS,
				I32Eqz,
				If(I32),
				I32Const(4),
				Else,
				LocalGet(firstByte),
				I32Const(224),
				I32LtS,
				I32Eqz,
				If(I32),
				I32Const(3),
				Else,
				LocalGet(firstByte),
				I32Const(192),
				I32LtS,
				I32Eqz,
				If(I32),
				I32Const(2),
				Else,
				I32Const(1),
				End,
				End,
				End,
				LocalSet(step),
				LocalGet(scan),
				LocalSet(start),
				LocalGet(scan),
				LocalGet(step),
				I32Add,
				LocalSet(scan)
			];
		appendSplitPart(body, arrayType, arrayStorage, sourceLocal, result, count, start, scan);
		body = body.concat([Br(0), End, End, Else, I32Const(0), LocalSet(scan), Block(null), Loop(null)]);
		body = body.concat([
			LocalGet(scan),
			LocalGet(separatorLength),
			I32Add,
			LocalGet(sourceLength),
			I32LeS,
			I32Eqz,
			BrIf(1),
			I32Const(0),
			LocalSet(separatorIndex),
			Block(null),
			Loop(null),
			LocalGet(separatorIndex),
			LocalGet(separatorLength),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(sourceStorage),
			LocalGet(sourceLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(scan),
			I32Add,
			LocalGet(separatorIndex),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			LocalGet(separatorStorage),
			LocalGet(separatorLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(separatorIndex),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			I32Eq,
			I32Eqz,
			BrIf(1),
			LocalGet(separatorIndex),
			I32Const(1),
			I32Add,
			LocalSet(separatorIndex),
			Br(0),
			End,
			End,
			LocalGet(separatorIndex),
			LocalGet(separatorLength),
			I32Eq,
			If(null)
		]);
		appendSplitPart(body, arrayType, arrayStorage, sourceLocal, result, count, start, scan);
		body = body.concat([
			LocalGet(scan),
			LocalGet(separatorLength),
			I32Add,
			LocalSet(scan),
			LocalGet(scan),
			LocalSet(start),
			Else,
			LocalGet(scan),
			I32Const(1),
			I32Add,
			LocalSet(scan),
			End,
			Br(0),
			End,
			End
		]);
		appendSplitPart(body, arrayType, arrayStorage, sourceLocal, result, count, start, sourceLength);
		body.push(End);
		body = body.concat([LocalGet(result), LocalSet(destination)]);
		return body;
	}

	function stringIndexOf(value:Int, needle:Int, start:Null<Int>, destination:Int):Array<WasmInstruction>
		return stringSearch(value, needle, start, destination, false);

	function stringLastIndexOf(value:Int, needle:Int, start:Null<Int>, destination:Int):Array<WasmInstruction>
		return stringSearch(value, needle, start, destination, true);

	function stringSearch(value:Int, needle:Int, start:Null<Int>, destination:Int,
			reverse:Bool):Array<WasmInstruction> {
		return [
			I32Const(-1),
			LocalSet(destination),
			LocalGet(value),
			RefIsNull,
			I32Eqz,
			LocalGet(needle),
			RefIsNull,
			I32Eqz,
			I32And,
			If(null)
		].concat(compiler.backend.wasm.WasmUtf16Strings.indexOf(utf8String(value), utf8String(needle),
			() -> allocateLocal(I32), start, reverse, destination))
			.concat([End]);
	}

	function stringSubstring(valueLocal:Int, startArgument:Int, endArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		return compiler.backend.wasm.WasmUtf16Strings.substring(utf8String(valueLocal), () -> allocateLocal(I32),
			startArgument, endArgument, size -> [
				LocalGet(size),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage)
			],
			(sourceOffset, targetOffset, size) -> [
				LocalGet(storage),
				LocalGet(targetOffset),
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(sourceOffset),
				I32Add,
				LocalGet(size),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex)
			], (offset, byte) -> [
				LocalGet(storage),
				LocalGet(offset),
				LocalGet(byte),
				ArraySet(plan.byteArrayTypeIndex)
			], (size, units) -> [
				LocalGet(storage),
				I32Const(0),
				LocalGet(size),
				LocalGet(units),
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination)
			]);
	}

	function stringByteSubstring(valueLocal:Int, startArgument:Int, endArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var valueLength = allocateLocal(I32),
			start = allocateLocal(I32),
			end = allocateLocal(I32),
			length = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			body:Array<WasmInstruction> = [
				LocalGet(valueLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(valueLength),
				Else,
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(valueLength),
				End,
				LocalGet(startArgument),
				LocalSet(start),
				LocalGet(endArgument),
				LocalSet(end),
				LocalGet(start),
				I32Const(0),
				I32LtS,
				If(null),
				I32Const(0),
				LocalSet(start),
				End,
				LocalGet(end),
				LocalGet(start),
				I32LtS,
				If(null),
				LocalGet(start),
				LocalSet(end),
				End,
				LocalGet(valueLength),
				LocalGet(start),
				I32LtS,
				If(null),
				LocalGet(valueLength),
				LocalSet(start),
				End,
				LocalGet(valueLength),
				LocalGet(end),
				I32LtS,
				If(null),
				LocalGet(valueLength),
				LocalSet(end),
				End,
				LocalGet(end),
				LocalGet(start),
				I32LtS,
				If(null),
				LocalGet(start),
				LocalSet(end),
				End,
				LocalGet(end),
				LocalGet(start),
				I32Sub,
				LocalSet(length),
				LocalGet(length),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage),
				LocalGet(length),
				I32Eqz,
				I32Eqz,
				If(null),
				LocalGet(storage),
				I32Const(0),
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(start),
				I32Add,
				LocalGet(length),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
				End,
				LocalGet(storage),
				I32Const(0),
				LocalGet(length),
				I32Const(0),
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination)
			].concat(countUnits(destination, valueLocal));
		return body;
	}

	function stringCase(valueLocal:Int, destination:Int, lowercase:Bool):Array<WasmInstruction> {
		var valueLength = allocateLocal(I32),
			start = allocateLocal(I32),
			end = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			index = allocateLocal(I32),
			code = allocateLocal(I32),
			minimum = lowercase ? 65 : 97,
			maximum = lowercase ? 90 : 122,
			delta = lowercase ? 32 : -32,
			body:Array<WasmInstruction> = [
				LocalGet(valueLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(valueLength),
				Else,
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(valueLength),
				End,
				I32Const(0),
				LocalSet(start),
				LocalGet(valueLength),
				LocalSet(end)
			];
		body = body.concat(stringByteSubstring(valueLocal, start, end, destination));
		body = body.concat([
			LocalGet(destination),
			StructGet(plan.bytesTypeIndex, 0),
			LocalSet(storage),
			I32Const(0),
			LocalSet(index),
			Block(null),
			Loop(null),
			LocalGet(end),
			LocalGet(index),
			I32LeS,
			BrIf(1),
			LocalGet(storage),
			LocalGet(index),
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			LocalSet(code),
			LocalGet(code),
			I32Const(minimum),
			I32LtS,
			I32Eqz,
			LocalGet(code),
			I32Const(maximum),
			I32LeS,
			I32And,
			If(null),
			LocalGet(storage),
			LocalGet(index),
			LocalGet(code),
			I32Const(delta),
			I32Add,
			ArraySet(plan.byteArrayTypeIndex),
			End,
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(0),
			End,
			End
		]);
		return body;
	}

	function appendSplitPart(body:Array<WasmInstruction>, arrayType:Int, arrayStorage:Int, sourceLocal:Int,
			resultLocal:Int, countLocal:Int, startLocal:Int, endLocal:Int):Void {
		var part = allocateLocal(Ref({nullable: false, heap: Type(plan.bytesTypeIndex)}));
		body.push(LocalGet(sourceLocal));
		body.push(StructGet(plan.bytesTypeIndex, 0));
		body.push(LocalGet(sourceLocal));
		body.push(StructGet(plan.bytesTypeIndex, 1));
		body.push(LocalGet(startLocal));
		body.push(I32Add);
		body.push(LocalGet(endLocal));
		body.push(LocalGet(startLocal));
		body.push(I32Sub);
		body.push(I32Const(0));
		body.push(StructNew(plan.bytesTypeIndex));
		body.push(LocalSet(part));
		for (instruction in countUnits(part, sourceLocal))
			body.push(instruction);
		body.push(LocalGet(resultLocal));
		body.push(StructGet(arrayType, WasmGcTypePlan.arrayDataFieldIndex()));
		body.push(RefCast({nullable: false, heap: Type(arrayStorage)}));
		body.push(LocalGet(countLocal));
		body.push(LocalGet(part));
		body.push(ArraySet(arrayStorage));
		body.push(LocalGet(resultLocal));
		body.push(LocalGet(countLocal));
		body.push(I32Const(1));
		body.push(I32Add);
		body.push(StructSet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()));
		body.push(LocalGet(countLocal));
		body.push(I32Const(1));
		body.push(I32Add);
		body.push(LocalSet(countLocal));
	}

	/** Array<String>.join; concatStrings writes null elements and a null separator as "null", as Haxe does. */
	function arrayJoinBytes(arrayLocal:Int, separatorLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(Bytes),
			storageType = plan.arrayStorageType(Bytes),
			length = allocateLocal(I32),
			index = allocateLocal(I32),
			empty = allocateLocal(Ref({
				nullable: false,
				heap: Type(plan.bytesTypeIndex)
			})),
			accumulator = allocateLocal(Ref({nullable: false, heap: Type(plan.bytesTypeIndex)})),
			separator = allocateLocal(valueType(Bytes)),
			element = allocateLocal(valueType(Bytes)),
			body:Array<WasmInstruction> = [
				I32Const(0),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				I32Const(0),
				I32Const(0),
				I32Const(0),
				StructNew(plan.bytesTypeIndex),
				LocalSet(empty),
				LocalGet(empty),
				LocalSet(accumulator),
				LocalGet(separatorLocal),
				LocalSet(separator),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				I32Const(0),
				LocalSet(index),
				Loop(null),
				LocalGet(index),
				LocalGet(length),
				I32LtS,
				If(null),
				LocalGet(index),
				I32Eqz,
				If(null),
				Else
			];
		body = body.concat(concatStrings(accumulator, separator, accumulator));
		body = body.concat([
			End,
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalGet(index),
			ArrayGet(storageType),
			LocalSet(element)
		]);
		body = body.concat(concatStrings(accumulator, element, accumulator));
		body = body.concat([
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End,
			LocalGet(accumulator),
			LocalSet(destination)
		]);
		return body;
	}

	function bytesEqual(output:Int, leftLocal:Int, rightLocal:Int):Array<WasmInstruction> {
		var leftLength = allocateLocal(I32),
			rightLength = allocateLocal(I32),
			index = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(leftLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(leftLength),
				Else,
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(leftLength),
				End,
				LocalGet(rightLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(rightLength),
				Else,
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(rightLength),
				End,
				I32Const(0),
				LocalSet(output),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32Eq,
				If(null),
				I32Const(1),
				LocalSet(output),
				I32Const(0),
				LocalSet(index),
				Block(null),
				Loop(null),
				LocalGet(index),
				LocalGet(leftLength),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I32Eq,
				I32Eqz,
				If(null),
				I32Const(0),
				LocalSet(output),
				Br(2),
				End,
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalSet(index),
				Br(0),
				End,
				End,
				End
			];
		// Handle null before comparing lengths: null and "" both have length zero.
		return [
			LocalGet(leftLocal),
			RefIsNull,
			LocalGet(rightLocal),
			RefIsNull,
			I32Or,
			If(null),
			LocalGet(leftLocal),
			RefIsNull,
			LocalGet(rightLocal),
			RefIsNull,
			I32And,
			LocalSet(output),
			Else
		].concat(body).concat([End]);
	}

	function stringCompare(leftLocal:Int, rightLocal:Int, destination:Int):Array<WasmInstruction> {
		var leftLength = allocateLocal(I32),
			rightLength = allocateLocal(I32),
			commonLength = allocateLocal(I32),
			index = allocateLocal(I32),
			leftByte = allocateLocal(I32),
			rightByte = allocateLocal(I32),
			result = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(leftLocal),
				RefIsNull,
				If(null),
				LocalGet(rightLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(destination),
				Else,
				I32Const(-1),
				LocalSet(destination),
				End,
				Else,
				LocalGet(rightLocal),
				RefIsNull,
				If(null),
				I32Const(1),
				LocalSet(destination),
				Else,
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(leftLength),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(rightLength),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32LtS,
				If(I32),
				LocalGet(leftLength),
				Else,
				LocalGet(rightLength),
				End,
				LocalSet(commonLength),
				I32Const(0),
				LocalSet(index),
				I32Const(0),
				LocalSet(result),
				Block(null),
				Loop(null),
				LocalGet(index),
				LocalGet(commonLength),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalSet(leftByte),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalSet(rightByte),
				LocalGet(leftByte),
				LocalGet(rightByte),
				I32LtS,
				If(null),
				I32Const(-1),
				LocalSet(result),
				Br(2),
				End,
				LocalGet(rightByte),
				LocalGet(leftByte),
				I32LtS,
				If(null),
				I32Const(1),
				LocalSet(result),
				Br(2),
				End,
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalSet(index),
				Br(0),
				End,
				End,
				LocalGet(result),
				I32Eqz,
				If(null),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32LtS,
				If(I32),
				I32Const(-1),
				Else,
				LocalGet(rightLength),
				LocalGet(leftLength),
				I32LtS,
				If(I32),
				I32Const(1),
				Else,
				I32Const(0),
				End,
				End,
				LocalSet(result),
				End,
				LocalGet(result),
				LocalSet(destination),
				End,
				End
			];
		return body;
	}

	static function requireHandled(result:WasmLoweringResult):Array<WasmInstruction>
		return switch result {
			case Handled(instructions): instructions;
			case UseDefault: throw new InternalError("Wasm GC representation unexpectedly declined a required operation");
		};

	static function isNamedAbstract(type:IrType, name:String):Bool
		return switch type {
			case Abstract(abstractName): abstractName == name;
			default: false;
		};

	static function requireArrayElement(type:IrType):IrType
		return switch type {
			case Array(element): element;
			default: throw new InternalError('Wasm GC array operation requires an array, got ${Std.string(type)}');
		};

	static function requireIteratorElement(type:IrType):IrType
		return switch type {
			case Iterator(element): element;
			default: throw new InternalError('Wasm GC iterator operation requires an iterator, got ${Std.string(type)}');
		};

	static function requireEnumName(type:IrType):String
		return switch type {
			case Enum(name): name;
			default: throw new InternalError('Wasm GC enum operation requires an enum, got ${Std.string(type)}');
		};

	public static function arrayNativeSuffix(type:IrType):String
		return switch type {
			// Wasm GC holds a raw pointer or a native callback in an i32.
			case RawPtr, Abstract("native_callback"): "i32";
			default: IrArrayNatives.kindOf(type);
		};

	static function requireObjectName(type:IrType):String
		return switch type {
			case Obj(name): name;
			default: throw new InternalError('Wasm GC field access requires an object reference, got ${Std.string(type)}');
		};

	/** The value object `ir` makes with id `id` (a scalar method's receiver state), or null when it makes none. */
	static function scalarReceiver(ir:IrBody, id:Int):Null<IrValue> {
		for (block in 0...ir.blockCount()) {
			var row = ir.firstRow(block);
			while (row >= 0) {
				if (ir.opcode(row) == IrOpcode.ValueInit && (ir.output(row):Int) == id)
					return ir.value(ir.output(row));
				row = ir.nextRow(row);
			}
		}
		return null;
	}

}

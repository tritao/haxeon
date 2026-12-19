package compiler.backend.wasm.gc;

import compiler.core.Symbol.SymbolTable;
import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.ir.IrInstructions;
import compiler.ir.IrOpcode;
import compiler.ir.IrBody;
import compiler.core.InternalError;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrTypeTools;
import compiler.ir.IrTypeIdentity;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmClosureIdentity;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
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
import compiler.backend.wasm.lower.WasmScalarLocals.WasmScalarLocal;
import compiler.backend.wasm.runtime.WasmScalarAbi;

/**
 * Native Wasm GC representation: engine references and declared struct/array fields. This class holds the value, call
 * and model operations and dispatches runtime calls; WasmGcAggregates, WasmGcBytes and WasmGcStrings lower the rest.
 */
@:allow(compiler.backend.wasm.gc.WasmGcAggregates)
@:allow(compiler.backend.wasm.gc.WasmGcBytes)
@:allow(compiler.backend.wasm.gc.WasmGcStrings)
class WasmGcRepresentation implements WasmValueRepresentation implements WasmAggregateRepresentation implements WasmCallRepresentation implements WasmModelRepresentation {
	/** Global holding the module's static data array (see WasmGcModuleBuilder.addGcStaticData). */
	public static inline final STATIC_DATA_GLOBAL = "__haxeon_static_data";

	final gc:WasmGcContext;
	final plan:WasmGcTypePlan;
	final functionContext:Null<WasmGcFunctionContext>;
	var _aggregates:Null<WasmGcAggregates> = null;
	var _bytes:Null<WasmGcBytes> = null;
	var _strings:Null<WasmGcStrings> = null;
	var aggregates(get, never):WasmGcAggregates;
	var bytes(get, never):WasmGcBytes;
	var strings(get, never):WasmGcStrings;

	public function new(gc:WasmGcContext, ?functionContext:WasmGcFunctionContext) {
		this.gc = gc;
		this.plan = gc.plan;
		this.functionContext = functionContext;
		_aggregates = new WasmGcAggregates(this);
		_bytes = new WasmGcBytes(this);
		_strings = new WasmGcStrings(this);
	}

	inline function get_aggregates():WasmGcAggregates {
		var value = _aggregates;
		if (value == null)
			_aggregates = value = new WasmGcAggregates(this);
		return value;
	}

	inline function get_bytes():WasmGcBytes {
		var value = _bytes;
		if (value == null)
			_bytes = value = new WasmGcBytes(this);
		return value;
	}

	inline function get_strings():WasmGcStrings {
		var value = _strings;
		if (value == null)
			_strings = value = new WasmGcStrings(this);
		return value;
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
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK): true;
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

	public function raiseFailure(failure:WasmRuntimeFailure):Null<Array<WasmInstruction>>
		return gc.raiseFailure(failure);

	public function raiseFunction():Null<Int>
		return gc.functions.get(StdlibNames.RUNTIME_ERROR_RAISE);

	public function constantString(value:String, destination:Int, strings:Map<String, Int>):WasmLoweringResult
		return gc.stringLiteral(value, destination);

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
		return advance ? aggregates.valueIteratorAdvance(iterator, destination,
			iteratorLocal) : aggregates.valueIteratorArray(iterator,
			destination, iteratorLocal);

	/** The runtime calls the interop representation leaves to shared lowering go through this representation's own. */
	public function runtimeCallFallback(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult
		return lowerRuntimeCall(name, output, arguments, outputLocal, argumentLocals);

	public function runtimeFunction(name:String):Int
		return WasmModuleSupport.requiredFunctionIndex(gc.functions, name);

	public function hasScalarCall(name:String):Bool {
		var id = compiler.core.Symbol.SymbolTable.known(name);
		return !id.isNone() && plan.scalarSignatures.exists(id);
	}

	public function hasScalarClosure(type:IrType):Bool {
		var id = compiler.core.Symbol.SymbolTable.known(IrTypeIdentity.text(type));
		return !id.isNone() && plan.scalarClosures.exists(id);
	}

	public function hasScalarVirtual(receiver:IrType, method:String):Bool {
		var id = compiler.core.Symbol.SymbolTable.known(WasmScalarAbi.virtualKey(receiver, method));
		return !id.isNone() && plan.scalarVirtuals.exists(id);
	}

	/** Turn an uncaught method exception into receiver state plus the original exception. */
	public function scalarExceptionWrapper(ir:IrBody, body:Array<WasmInstruction>, locals:Map<Int, Int>,
			tag:Null<Int>, cleanup:Array<WasmInstruction>):Null<Array<WasmInstruction>> {
		var irId = compiler.core.Symbol.SymbolTable.known(ir.name);
		var signature = irId.isNone() ? null : plan.scalarSignatures.get(irId);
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
		var id = compiler.core.Symbol.SymbolTable.known(name);
		var signature = id.isNone() ? null : plan.scalarSignatures.get(id);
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
		var vId = compiler.core.Symbol.SymbolTable.known(WasmScalarAbi.virtualKey(receiver.type, method));
		var virtual = vId.isNone() ? null : plan.scalarVirtuals.get(vId);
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
		var liveTargets = [for (target in virtual.targets) if (plan.hasObjectType(target.typeName)) target];
		if (liveTargets.length == 0)
			return [Unreachable];
		var body:Array<WasmInstruction> = [];
		for (index in 0...liveTargets.length) {
			var target = liveTargets[index],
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
			body = body.concat(index < liveTargets.length - 1 ? [Else] : [Else, Unreachable]);
		}
		for (_ in liveTargets)
			body.push(End);
		return body;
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
				else if (name == compiler.ir.IrReceiverCheck.CHECK_FIELD)[];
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
					WasmGcAggregates.appendFieldNarrowing(body, plan.objectField(candidate.typeName, name));
					body.push(LocalSet(scalarFieldLocal(candidate, name)));
					body;
				}
			default: null;
		};
	}

	static function scalarFieldLocal(candidate:WasmScalarLocal,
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

	/**
	 * `value` as a Dynamic. A sized number (an array element's type, held in its compute type) boxes at its width, in its
	 * family's layout (WasmNumberBoxes): a UInt32's value zero-extended, a Float32's widened.
	 */
	public function toDynamic(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult {
		switch value.type {
			case EnumTag(nameSym): var name = nameSym.name();
				return [
					LocalGet(valueLocal),
					Call(WasmModuleSupport.requiredFunctionIndex(gc.functions, gc.enumTagAdapter(name, true))),
					LocalSet(destination)
				];
			default:
		}
		var boxed = switch value.type {
			case I32, Bool, I64, F32, F64, I8, U8, I16, U16, U32, U64, TypeRef, RawPtr:
				plan.boxedPrimitiveType(value.type);
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK):
				plan.boxedPrimitiveType(value.type);
			default: null;
		};
		if (boxed == null)
			return switch value.type {
				// The pointer address stays inside the managed NativePointer wrapper. Dynamic retains
				// that wrapper; SafeCast still refuses to recover a native pointer from Dynamic.
				case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER):
					[LocalGet(valueLocal), LocalSet(destination)];
				case Obj(_), Enum(_), Array(_), Iterator(_), Function(_, _), Bytes, ManagedBytes, Dyn, Abstract(_),
					Virtual(_), Structure(_):
					[LocalGet(valueLocal), LocalSet(destination)];
				default:
					throw new InternalError('Wasm GC cannot convert ${IrTypeIdentity.text(value.type)} to Dynamic yet');
			};
		return switch value.type {
			case _ if (value.type.match(RawPtr | TypeRef) || isNativeCallbackType(value.type)):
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
			// A value becomes a structure unchecked, as in Haxe: its accesses read it by name when it is not the record.
			case Structure(_):
				return [LocalGet(valueLocal), LocalSet(destination)];
			case EnumTag(nameSym): var name = nameSym.name();
				if (compiler.ir.IrVerifier.sameType(output.type, value.type))
					return [LocalGet(valueLocal), LocalSet(destination)];
				return [
					LocalGet(valueLocal),
					Call(WasmModuleSupport.requiredFunctionIndex(gc.functions, gc.enumTagAdapter(name, false))),
					LocalSet(destination)
				];
			default:
		}
		var boxType = switch output.type {
			case I32, Bool, I64, F32, F64, TypeRef, RawPtr if ((switch (value.type) {
				case Dyn: true;
				default: false;
			})): plan.boxedPrimitiveType(output.type);
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK && (switch (value.type) {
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
			// Null reads as zero, as HashLink's hl_dyn_casti does; a box of another type fails the cast (ADR 0033).
			return [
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
			].concat(bytes.trapInstructions(InvalidCast)).concat([End]).concat(unbox).concat([End]);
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
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER && (switch (value.type) {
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
			case Virtual(interfaceNameSym): var interfaceName = interfaceNameSym.name();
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
			case _ if (compiler.ir.IrVerifier.sameType(output.type, value.type)):
				[LocalGet(valueLocal), LocalSet(destination)];
			default:
				throw new InternalError('Wasm GC cannot cast ${IrTypeIdentity.text(value.type)} to ${IrTypeIdentity.text(output.type)} yet');
		};
	}

	public function toVirtual(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult
		return switch value.type {
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER)
				: throw new InternalError("Wasm GC cannot cast a borrowed native pointer to a virtual interface");
			case Obj(_), Enum(_), Array(_), Iterator(_), Function(_, _), Bytes, ManagedBytes, Dyn, Abstract(_),
				Virtual(_), Structure(_):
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
			case other: throw new InternalError('Wasm GC ExactCast to ${IrTypeIdentity.text(output.type)} is not a reference: $other');
		};

	public function equal(output:Int, left:IrValue, right:IrValue, leftLocal:Int,
			rightLocal:Int):Array<WasmInstruction> {
		if (isClosureType(left.type) || isClosureType(right.type))
			return identity(leftLocal).concat(identity(rightLocal)).concat([RefEq, LocalSet(output)]);
		return switch left.type {
			case Obj(_), Enum(_), Array(_), Iterator(_), Function(_, _), Bytes, ManagedBytes:
				[LocalGet(leftLocal), LocalGet(rightLocal), RefEq, LocalSet(output)];
			case I64:
				[LocalGet(leftLocal), LocalGet(rightLocal), I64Eq, LocalSet(output)];
			case F32:
				[LocalGet(leftLocal), LocalGet(rightLocal), F32Eq, LocalSet(output)];
			case F64:
				[LocalGet(leftLocal), LocalGet(rightLocal), F64Eq, LocalSet(output)];
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER):
				nativePointerRaw(leftLocal).concat(nativePointerRaw(rightLocal)).concat([I32Eq, LocalSet(output)]);
			case I32, EnumTag(_), Bool, TypeRef, RawPtr:
				[LocalGet(leftLocal), LocalGet(rightLocal), I32Eq, LocalSet(output)];
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK):
				[LocalGet(leftLocal), LocalGet(rightLocal), I32Eq, LocalSet(output)];
			case Dyn, SharedRef, Nullable(_), Abstract(_), Virtual(_), Structure(_):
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

	static function isClosureType(type:IrType):Bool
		return switch type {
			case Function(_, _): true;
			case Nullable(inner): isClosureType(inner);
			default: false;
		};

	/** Pushes a value's identity as an eqref: an adapted closure's original (`WasmClosureIdentity`), else the value. */
	function identity(local:Int):Array<WasmInstruction> {
		var unwrap = gc.functions.get(WasmClosureIdentity.FUNCTION);
		return unwrap == null ? [LocalGet(local), RefCast({nullable: true, heap: Eq})] : [
			LocalGet(local),
			Call(unwrap),
			RefCast({nullable: true, heap: Eq})
		];
	}

	public function dynamicEqual(output:Int, leftLocal:Int, rightLocal:Int):WasmLoweringResult {
		var instructions:Array<WasmInstruction> = [I32Const(0), LocalSet(output)];
		var boxedTypes:Array<IrType> = [Bool, RawPtr, TypeRef, Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK)];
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
		instructions = instructions.concat(strings.bytesEqual(output, leftBytes, rightBytes));
		instructions = instructions.concat([Else]).concat(identity(leftLocal)).concat(identity(rightLocal)).concat([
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
			if (!plan.hasEnumType(enumDecl.name))
				continue;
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
			.concat([LocalSet(outputLocal), Else]) // Anything else fails the cast (ADR 0033), as on HashLink.
			.concat(bytes.trapInstructions(InvalidCast))
			.concat([End, End, End]);
	}


	function dynamicTypeTest(valueLocal:Int, typeLocal:Int, outputLocal:Int,
			exact:Bool = false):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [I32Const(0), LocalSet(outputLocal)];
		var hasObjectRoot = plan.objectRootTypeIndex >= 0;
		var byClassId = gc.module.classSubtreeEnds >= 0 && hasObjectRoot;
		if (hasObjectRoot)
			body = body.concat(objectRootTypeTest(valueLocal, typeLocal, byClassId, exact));
		appendNumberTypeTests(body, valueLocal, typeLocal, outputLocal, exact);
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, Bool, plan.boxedPrimitiveType(Bool));
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, RawPtr, plan.boxedPrimitiveType(RawPtr));
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK),
			plan.boxedPrimitiveType(Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK)));
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, TypeRef, plan.boxedPrimitiveType(TypeRef));
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, Bytes, plan.bytesTypeIndex);
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, ManagedBytes, plan.managedBytesTypeIndex);
		appendTypeTest(body, valueLocal, typeLocal, outputLocal, Abstract(compiler.ir.IrTypeTools.NATIVE_POINTER),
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
		// With `objectRootTypeIndex`, exact object matches (and all exact tests) are answered in O(1) above;
		// only non-classId base types with live subclasses still need a structural `ref.test`.
		var hasSubtypes:Map<String, Bool> = [];
		if (hasObjectRoot && !exact)
			for (object in plan.program.objects) {
				var base = object.base;
				if (base != null && plan.hasObjectType(object.name))
					hasSubtypes.set(base, true);
			}
		if (!hasObjectRoot || !exact) {
			for (object in plan.program.objects) {
				if (!plan.hasObjectType(object.name))
					continue;
				// An object with a class id was answered by its id.
				if (byClassId && plan.program.classIds.ids.exists(object.name))
					continue;
				// A leaf object without subclasses was answered by the exact `rawId == typeLocal` check above.
				if (hasObjectRoot && !hasSubtypes.exists(object.name))
					continue;
				appendTypeTest(body, valueLocal, typeLocal, outputLocal, Obj(SymbolTable.intern(object.name)),
					plan.objectType(object.name));
			}
		}
		for (enumDecl in plan.program.enums)
			if (plan.hasEnumType(enumDecl.name))
				appendTypeTest(body, valueLocal, typeLocal, outputLocal, Enum(SymbolTable.intern(enumDecl.name)),
					plan.enumType(enumDecl.name));
		appendArrayTypeTest(body, valueLocal, typeLocal, outputLocal);
		for (interfaceDecl in plan.program.interfaces)
			appendInterfaceTypeTest(body, valueLocal, typeLocal, outputLocal, interfaceDecl.name);
		return body;
	}

	/**
	 * O(1) type test for every Wasm GC object struct (all inherit `objectRootTypeIndex` with their runtime type id
	 * at field 0). Answers exact matches immediately, and for objects with a dense class id answers superclass and
	 * interface checks via the subtree table (`WasmModule.classSubtreeEnds`) and `WasmModuleSupport.classIdTests`.
	 */
	function objectRootTypeTest(valueLocal:Int, typeLocal:Int, byClassId:Bool,
			exact:Bool = false):Array<WasmInstruction> {
		var root = plan.objectRootTypeIndex;
		if (exact)
			return [
				LocalGet(valueLocal), RefTest({nullable: false, heap: Type(root)}), If(null),
				LocalGet(valueLocal), RefCast({nullable: false, heap: Type(root)}), StructGet(root, 0),
				LocalGet(typeLocal), I32Eq, Return,
				End
			];
		var rawId = allocateLocal(I32);
		var body:Array<WasmInstruction> = [
			LocalGet(valueLocal), RefTest({nullable: false, heap: Type(root)}), If(null),
			LocalGet(valueLocal), RefCast({nullable: false, heap: Type(root)}), StructGet(root, 0), LocalTee(rawId),
			LocalGet(typeLocal), I32Eq, If(null), I32Const(1), Return, End
		];
		if (byClassId) {
			var staticData = gc.globals.get(STATIC_DATA_GLOBAL);
			if (staticData == null)
				throw new InternalError("Wasm GC class subtree ends need the static data global");
			var count = plan.runtimeTypeIds.classHashes.length,
				base = compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE,
				classId = allocateLocal(I32),
				tested = allocateLocal(I32);
			body = body.concat([
				LocalGet(rawId), I32Const(base), I32Sub, LocalTee(classId), I32Const(count), I32LtU, If(null),
				LocalGet(typeLocal), I32Const(base), I32Sub, LocalTee(tested), I32Const(count), I32LtU, If(null),
				LocalGet(classId), LocalGet(tested), I32Sub, GlobalGet(staticData), LocalGet(tested),
				I32Const(gc.module.classSubtreeEnds >> 2), I32Add, ArrayGet(plan.staticDataTypeIndex), LocalGet(tested),
				I32Sub, I32LtU,
				Return,
				End
			]);
			for (test in compiler.backend.wasm.WasmModuleSupport.classIdTests(plan.program, gc.module))
				body = body.concat([LocalGet(typeLocal), I32Const(test.typeId), I32Eq, If(null)])
					.concat(compiler.backend.wasm.WasmModuleSupport.classIdIn(classId, test.ranges))
					.concat([Return, End]);
			body = body.concat([I32Const(0), Return, End]);
		}
		body.push(End);
		return body;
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
		var implementors = plan.interfaceImplementors(interfaceName);
		if (implementors.length == 0)
			return;
		body.push(LocalGet(typeLocal));
		body.push(I32Const(plan.runtimeTypeIds.id(Virtual(SymbolTable.intern(interfaceName)))));
		body.push(I32Eq);
		body.push(If(null));
		body.push(I32Const(0));
		for (implementorType in implementors) {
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
			IrType.Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK)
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
		var liveTargets = [for (target in targets) if (plan.hasObjectType(target.typeName)) target];
		// No live class in the program implements the interface, so no receiver can reach this call; trap like Wasm32.
		if (liveTargets.length == 0)
			return [Unreachable];
		var instructions:Array<WasmInstruction> = [];
		for (index in 0...liveTargets.length) {
			var target = liveTargets[index],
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
			instructions = instructions.concat(index < liveTargets.length - 1 ? [Else] : [Else, Unreachable]);
		}
		for (_ in liveTargets)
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
					case _: throw new InternalError('Wasm GC cannot pass ${IrTypeIdentity.text(argument.type)} to interface parameter ${IrTypeIdentity.text(targetType)}');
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
					case _: throw new InternalError('Wasm GC cannot return ${IrTypeIdentity.text(sourceType)} from interface method as ${IrTypeIdentity.text(output.type)}');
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
		body = body.concat(bytes.trapInstructions(MisalignedStaticData));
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
		if (WasmGcModuleBuilder.isOutlinedGcNative(name)) {
			var fnIndex = gc.functions.get(name);
			if (fnIndex != null) {
				var call:Array<WasmInstruction> = [for (local in argumentLocals) LocalGet(local)];
				call.push(Call(fnIndex));
				if ((switch (output.type) {
					case Void: false;
					default: true;
				})) call.push(LocalSet(outputLocal));
				return Handled(call);
			}
		}
		if (name == "__runtime_ascii_string" || name == StdlibNames.RUNTIME_DATA_ASCII_STRING) {
			if (!compiler.ir.IrVerifier.sameType(output.type, Bytes)
				|| arguments.length != 1
				|| !compiler.ir.IrVerifier.sameType(arguments[0].type, I32)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC runtime asciiString signature");
			return bytes.asciiString(argumentLocals[0], outputLocal);
		}
		if (name == "__runtime_set_ascii" || name == StdlibNames.RUNTIME_DATA_SET_ASCII) {
			if (!compiler.ir.IrVerifier.sameType(output.type, Void)
				|| arguments.length != 3
				|| !compiler.ir.IrVerifier.sameType(arguments[0].type, Bytes)
				|| !compiler.ir.IrVerifier.sameType(arguments[1].type, I32)
				|| !compiler.ir.IrVerifier.sameType(arguments[2].type, I32)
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
			if (!compiler.ir.IrVerifier.sameType(output.type, I32)
				|| arguments.length != 1
				|| !compiler.ir.IrVerifier.sameType(arguments[0].type, name == "__f32_to_i32_bits" ? F32 : F64)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm Float32 bit conversion signature");
			return [LocalGet(argumentLocals[0])].concat(name == "__float_to_f32_bits" ? [F32DemoteF64] : [])
				.concat([I32ReinterpretF32, LocalSet(outputLocal)]);
		}
		if (name == "__i32_to_f32_bits" || name == "__f32_bits_to_float") {
			if (!compiler.ir.IrVerifier.sameType(output.type, name == "__i32_to_f32_bits" ? F32 : F64)
				|| arguments.length != 1
				|| !compiler.ir.IrVerifier.sameType(arguments[0].type, I32)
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
			return strings.dynamicString(argumentLocals[0], outputLocal);
		}
		if (gc.closureProbeQueryTargets.exists(name)) {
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
					case Obj(objectNameSym): var objectName = objectNameSym.name();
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
								I32Const(plan.runtimeTypeIds.id(Obj(SymbolTable.intern(objectName)))),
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
				|| !compiler.ir.IrVerifier.sameType(arguments[0].type, Dyn)
				|| !compiler.ir.IrVerifier.sameType(output.type, Bool))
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
		return switch bytes.lowerRuntimeCall(name, output, arguments, outputLocal, argumentLocals) {
			case UseDefault:
				switch strings.lowerRuntimeCall(name, output, arguments, outputLocal, argumentLocals) {
					case UseDefault: aggregates.lowerRuntimeCall(name, output, arguments, outputLocal, argumentLocals);
					case handled: handled;
				}
			case handled: handled;
		};
	}

	static function isNativePointerType(type:IrType):Bool
		return switch type {
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER): true;
			case _: false;
		};

	public function staticClosure(name:String, type:IrType, tableSlots:Map<String, Int>,
			destination:Int):WasmLoweringResult {
		// The receiver-query intrinsic compares the known target slot and never reads its marker operand.
		if (gc.closureProbeTargets.exists(name))
			return [RefNull(Type(plan.closureTypeIndex)), LocalSet(destination)];
		var tableSlot = tableSlots.get(name);
		if (tableSlot == null)
			throw new InternalError('Wasm GC closure target "$name" has no stable table slot');
		// A static closure holds no state, so one per target and signature serves every use.
		var signature = WasmGcClosureAdapters.signatureId(plan, type), global = gc.staticClosureGlobal(name, signature);
		return [
			GlobalGet(global),
			RefIsNull,
			If(null),
			I32Const(tableSlot * 2 + 1),
			RefNull(Any),
			I32Const(signature),
			StructNew(plan.closureTypeIndex),
			GlobalSet(global),
			End,
			GlobalGet(global),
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

	// WasmAggregateRepresentation, lowered by WasmGcAggregates.
	public function newObject(typeName:String, destination:Int):Array<WasmInstruction>
		return aggregates.newObject(typeName, destination);

	public function fieldGet(object:IrValue, fieldName:String, destination:Int,
			objectLocal:Int):Array<WasmInstruction>
		return aggregates.fieldGet(object, fieldName, destination, objectLocal);

	public function fieldSet(object:IrValue, fieldName:String, objectLocal:Int, valueLocal:Int):Array<WasmInstruction>
		return aggregates.fieldSet(object, fieldName, objectLocal, valueLocal);

	public function arrayGet(array:IrValue, index:IrValue, destination:Int, arrayLocal:Int,
			indexLocal:Int):WasmLoweringResult
		return aggregates.arrayGet(array, index, destination, arrayLocal, indexLocal);

	public function arraySet(array:IrValue, index:IrValue, value:IrValue, arrayLocal:Int, indexLocal:Int,
			valueLocal:Int):WasmLoweringResult
		return aggregates.arraySet(array, index, value, arrayLocal, indexLocal, valueLocal);

	public function arraySize(array:IrValue, destination:Int, arrayLocal:Int):WasmLoweringResult
		return aggregates.arraySize(array, destination, arrayLocal);

	public function arrayFromData(element:IrType, length:Int, dataIndex:Int, destination:Int):WasmLoweringResult
		return aggregates.arrayFromData(element, length, dataIndex, destination);

	public function iteratorNew(array:IrValue, destination:Int, arrayLocal:Int):WasmLoweringResult
		return aggregates.iteratorNew(array, destination, arrayLocal);

	public function iteratorHasNext(iterator:IrValue, destination:Int, iteratorLocal:Int):WasmLoweringResult
		return aggregates.iteratorHasNext(iterator, destination, iteratorLocal);

	public function iteratorNext(iterator:IrValue, output:IrValue, destination:Int,
			iteratorLocal:Int):WasmLoweringResult
		return aggregates.iteratorNext(iterator, output, destination, iteratorLocal);

	public function makeEnum(typeName:String, constructor:Int, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):WasmLoweringResult
		return aggregates.makeEnum(typeName, constructor, arguments, destination, argumentLocals);

	public function enumIndex(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult
		return aggregates.enumIndex(value, destination, valueLocal);

	public function enumField(value:IrValue, constructor:Int, field:Int, destination:Int,
			valueLocal:Int):WasmLoweringResult
		return aggregates.enumField(value, constructor, field, destination, valueLocal);

	// String values and Std.string conversion, lowered by WasmGcStrings.
	public function enumStringConcatBody(left:Int, right:Int, destination:Int):Array<WasmInstruction>
		return strings.enumStringConcatBody(left, right, destination);

	public function enumStringAccessorBody(typeName:String, constructor:Int,
			fields:Array<IrType>):Array<WasmInstruction>
		return strings.enumStringAccessorBody(typeName, constructor, fields);

	public function enumStringNameBody(name:Int, result:Int):Array<WasmInstruction>
		return strings.enumStringNameBody(name, result);

	public function stdStringBody(valueLocal:Int, outputLocal:Int):Array<WasmInstruction>
		return strings.stdStringBody(valueLocal, outputLocal);

	static function requireHandled(result:WasmLoweringResult):Array<WasmInstruction>
		return switch result {
			case Handled(instructions): instructions;
			case UseDefault: throw new InternalError("Wasm GC representation unexpectedly declined a required operation");
		};

	static function isNamedAbstract(type:IrType, name:String):Bool
		return switch type {
			case Abstract(abstractNameSym): var abstractName = abstractNameSym.name();
				abstractName == name;
			default: false;
		};

	static function requireArrayElement(type:IrType):IrType
		return switch type {
			case Array(element): element;
			default: throw new InternalError('Wasm GC array operation requires an array, got ${IrTypeIdentity.text(type)}');
		};

	static function requireIteratorElement(type:IrType):IrType
		return switch type {
			case Iterator(element): element;
			default: throw new InternalError('Wasm GC iterator operation requires an iterator, got ${IrTypeIdentity.text(type)}');
		};

	static function requireEnumName(type:IrType):String
		return switch type {
			case Enum(nameSym): var name = nameSym.name();
				name;
			default: throw new InternalError('Wasm GC enum operation requires an enum, got ${IrTypeIdentity.text(type)}');
		};

	public static function arrayNativeSuffix(type:IrType):String
		return switch type {
			// Wasm GC holds a raw pointer or a native callback in an i32.
			case RawPtr: "i32";
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK): "i32";
			default: IrArrayNatives.kindOf(type);
		};

	static function requireObjectName(type:IrType):String
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: throw new InternalError('Wasm GC field access requires an object reference, got ${IrTypeIdentity.text(type)}');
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

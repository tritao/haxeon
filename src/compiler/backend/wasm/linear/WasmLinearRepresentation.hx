package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmClosureIdentity;
import compiler.core.Symbol.SymbolTable;
import compiler.core.StdlibNames;
import compiler.ir.IrTypeTools;
import compiler.ir.IrSymbol;
import compiler.ir.IrOpcode;
import compiler.ir.IrBody;
import compiler.core.InternalError;
import compiler.ir.IrTypeIdentity;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.Ir.IrObjectField;
import compiler.ir.IrFunction;
import compiler.backend.wasm.lower.WasmScalarLocals;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.ir.Ir.IrCNative;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmLayout.WasmFieldLayout;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.runtime.WasmCAbi;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.backend.wasm.WasmRepresentation.WasmAggregateRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmInteropRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmRepresentation.WasmValueRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmModelRepresentation;
import compiler.backend.wasm.runtime.WasmScalarAbi.WasmScalarSignature;

/** Linear32 representation: managed references remain i32 pointers into the custom heap. */
class WasmLinearRepresentation implements WasmValueRepresentation implements WasmAggregateRepresentation implements WasmInteropRepresentation implements WasmModelRepresentation {
	final layout:WasmLayout;
	final allocator:Int;
	final runtime:WasmLinearContext;
	final valueObjects:Map<String, Bool> = [];
	final scalarAbi:Null<WasmScalarAbi>;
	final scalarLocals:Null<WasmScalarLocals>;
	final scalarResults:Map<Int, Array<Int>> = [];
	final scalarResultTypes:Map<Int, Array<IrType>> = [];
	final allocateLocal:Null<WasmValueType->Int>;

	public final staticClosureDescriptors:Map<String, Int>;
	public final closureAdapters:Null<WasmLinearClosureAdapters>;

	public function new(layout:WasmLayout, allocator:Int, runtime:WasmLinearContext, ?scalarAbi:WasmScalarAbi,
			?ir:IrBody, ?allocateLocal:WasmValueType->Int, ?staticClosureDescriptors:Map<String, Int>,
			?closureAdapters:WasmLinearClosureAdapters) {
		this.layout = layout;
		this.allocator = allocator;
		this.runtime = runtime;
		this.scalarAbi = scalarAbi;
		this.staticClosureDescriptors = staticClosureDescriptors == null ? [] : staticClosureDescriptors;
		this.closureAdapters = closureAdapters;
		this.allocateLocal = allocateLocal;
		for (object in layout.program.objects)
			if (object.isValue && object.nativeLayout == null)
				valueObjects.set(object.name, true);
		scalarLocals = scalarAbi == null
			|| allocateLocal == null ? null : new WasmScalarLocals(ir, scalarAbi.isValue, physicalFields, valueType,
			allocateLocal);
		if (scalarAbi != null && allocateLocal != null && ir != null)
			for (block in 0...ir.blockCount()) {
				var row = ir.firstRow(block);
				while (row >= 0) {
					switch ir.opcode(row) {
						case IrOpcode.Call:
							var signature = scalarAbi.signatures.get(ir.symbol(row).symbolId());
							if (signature != null && (signature.mutatesReceiver || scalarAbi.isValue(signature.result)))
								reserveScalarResults(ir.value(ir.output(row)), scalarAbi.resultTypes(signature));
						case IrOpcode.MethodCall:
							var receiver = ir.value(ir.operand(row, 0)),
								method = IrSymbol.at(ir.aux(row) >> 1).name,
								keyId = compiler.core.Symbol.SymbolTable.known(WasmScalarAbi.virtualKey(receiver.type,
									method));
							if (!keyId.isNone() && scalarAbi.scalarVirtuals.exists(keyId)) {
								var virtual = scalarAbi.scalarVirtuals.get(keyId);
								if (virtual == null)
									throw new InternalError("Missing scalar virtual signature");
								if (scalarAbi.isValue(virtual.signature.result))
									reserveScalarResults(ir.value(ir.output(row)),
										scalarAbi.valueTypes(virtual.signature.result));
							}
						case IrOpcode.CallClosure:
							var closureKeyId = compiler.core.Symbol.SymbolTable
								.known(IrTypeIdentity.text(ir.valueType(ir.operand(row, 0))));
							if (!closureKeyId.isNone() && scalarAbi.scalarClosures.exists(closureKeyId)) {
								var out = ir.value(ir.output(row));
								if (scalarAbi.isValue(out.type))
									reserveScalarResults(out, scalarAbi.valueTypes(out.type));
							}
						default:
					}
					row = ir.nextRow(row);
				}
			}
	}

	function reserveScalarResults(output:IrValue, types:Array<IrType>):Void {
		var alloc = allocateLocal;
		if (alloc == null)
			throw new InternalError("Scalar Wasm results require function locals");
		scalarResultTypes.set(output.id, types);
		scalarResults.set(output.id, [for (type in types) alloc(valueType(type))]);
	}

	function physicalFields(name:String):Array<IrObjectField> {
		for (object in layout.program.objects)
			if (object.name == name)
				return object.fields;
		throw new InternalError('Unknown scalar value "$name"');
	}

	public function scalarLocal(ir:IrBody, row:Int, locals:Map<Int, Int>):Null<Array<WasmInstruction>> {
		var localsMap = scalarLocals;
		if (localsMap == null)
			return null;
		return switch ir.opcode(row) {
			case IrOpcode.ValueInit:
				var out = ir.value(ir.output(row));
				var candidate = localsMap.get(out);
				if (candidate == null) null;
				else {
					var body:Array<WasmInstruction> = [];
					for (field in candidate.declarations) {
						for (item in zeroValue(IrTypeTools.valueType(field.type)))
							body.push(item);
						body.push(LocalSet(requiredScalarField(candidate.fields, field.name)));
					}
					body;
				}
			case IrOpcode.FieldGet:
				var out = ir.value(ir.output(row)), owner = ir.value(ir.operand(row, 0)), name = ir.symbol(row).name;
				var candidate = localsMap.get(owner);
				if (candidate == null) null;
				else if (name == compiler.ir.IrReceiverCheck.CHECK_FIELD)[];
				else [
					LocalGet(requiredScalarField(candidate.fields, name)),
					LocalSet(requiredScalarValue(locals, out.id))
				];
			case IrOpcode.FieldSet:
				var owner = ir.value(ir.operand(row, 0)),
					name = ir.symbol(row).name,
					value = ir.value(ir.operand(row, 1));
				var candidate = localsMap.get(owner);
				if (candidate == null) null;
				else {
					var body:Array<WasmInstruction> = [LocalGet(requiredScalarValue(locals, value.id))],
						field:Null<IrObjectField> = null;
					for (item in candidate.declarations)
						if (item.name == name)
							field = item;
					if (field == null)
						throw new InternalError('Missing scalar field "$name"');
					appendScalarNarrowing(body, field);
					body.push(LocalSet(requiredScalarField(candidate.fields, name)));
					body;
				}
			default: null;
		};
	}

	static function requiredScalarField(fields:Map<String, Int>, name:String):Int {
		var local = fields.get(name);
		if (local == null)
			throw new InternalError('Missing scalar field "$name"');
		return local;
	}

	static function requiredScalarValue(locals:Map<Int, Int>, id:Int):Int {
		var local = locals.get(id);
		if (local == null)
			throw new InternalError('Missing scalar value $id');
		return local;
	}

	/** The scalar fields replace an object root and follow the original value's liveness. */
	public function scalarReferenceLocals():Map<Int, Array<Int>> {
		var result:Map<Int, Array<Int>> = [];
		if (scalarLocals == null)
			return result;
		for (id => candidate in scalarLocals.all()) {
			var references:Array<Int> = [];
			for (field in candidate.declarations)
				if (compiler.backend.wasm.WasmTarget.isReference(IrTypeTools.valueType(field.type))) {
					var local = candidate.fields.get(field.name);
					if (local == null)
						throw new InternalError('Missing scalar reference field "${field.name}"');
					references.push(local);
				}
			result.set(id, references);
		}
		for (id => types in scalarResultTypes) {
			var locals = scalarResults.get(id), references:Array<Int> = [];
			if (locals == null)
				continue;
			for (index in 0...types.length)
				if (compiler.backend.wasm.WasmTarget.isReference(types[index]))
					references.push(locals[index]);
			result.set(id, references);
		}
		return result;
	}

	static function appendScalarNarrowing(body:Array<WasmInstruction>, field:IrObjectField):Void {
		var native = field.nativeLayout, storage = compiler.ir.IrFieldStorage.scalar(field.type, null);
		if ((switch (IrTypeTools.valueType(field.type)) {
			case F32: true;
			default: false;
		}) && (native != null || storage != null))
			return; // A Float32 is already at its storage width.
		var size = native != null ? native.size : storage != null ? storage.size : 0,
			signed = native != null ? native.signed : storage != null && storage.signed,
			bits = switch IrTypeTools.valueType(field.type) {
				case I32: 32;
				case I64: 64;
				default: 0;
			};
		if (bits > 0 && size > 0 && size * 8 < bits) {
			var shift = bits - size * 8;
			body.push(bits == 64 ? I64Const(shift) : I32Const(shift));
			body.push(bits == 64 ? I64Shl : I32Shl);
			body.push(bits == 64 ? I64Const(shift) : I32Const(shift));
			body.push(bits == 64 ? (signed ? I64ShrS : I64ShrU) : (signed ? I32ShrS : I32ShrU));
		}
	}

	public function valueType(type:IrType):WasmValueType
		return WasmModuleSupport.requireValueType(type);

	public function zeroValue(type:IrType):Array<WasmInstruction>
		return switch type {
			case I64: [I64Const(0)];
			case F32: [F32Const(0)];
			case F64: [F64Const(0)];
			case Void: [];
			default: [I32Const(0)];
		};

	public function nullValue(type:IrType, destination:Int):Array<WasmInstruction>
		return [I32Const(0), LocalSet(destination)];

	public function constantString(value:String, destination:Int, strings:Map<String, Int>):WasmLoweringResult {
		if (strings.exists(value))
			return UseDefault;
		var pool = runtime.stringPool;
		if (pool == null || runtime.stringPoolFn < 0)
			return UseDefault;
		var id = pool.idOf(value);
		return id == null ? UseDefault : Handled([I32Const(id), Call(runtime.stringPoolFn), LocalSet(destination)]);
	}

	public function raiseFailure(failure:WasmRuntimeFailure):Null<Array<WasmInstruction>>
		return WasmLinearFailure.of(runtime).raiseCall(failure);

	public function raiseFunction():Null<Int>
		return runtime.functions.get(StdlibNames.RUNTIME_ERROR_RAISE);

	public function newObject(typeName:String, destination:Int):Array<WasmInstruction> {
		var object = layout.object(typeName),
			nativeLayout = object.nativeLayout,
			body:Array<WasmInstruction> = [
				I32Const(layout.object(typeName).size),
				Call(allocator),
				LocalSet(destination)
			];
		if (nativeLayout != null)
			body = body.concat([
				LocalGet(destination),
				I32Const(0),
				I32Const(nativeLayout.size + WasmLayout.FLAT_HEADER_SIZE),
				MemoryFill
			]);
		body = body.concat([
			LocalGet(destination),
			I32Const(layout.runtimeTypeIds.id(Obj(SymbolTable.intern(typeName)))),
			I32Store(0)
		]);
		return body;
	}

	public function fieldGet(object:IrValue, fieldName:String, destination:Int,
			objectLocal:Int):Array<WasmInstruction> {
		if (StringTools.startsWith(fieldName, WasmScalarAbi.RESULT_FIELD_PREFIX)) {
			var index = Std.parseInt(fieldName.substr(WasmScalarAbi.RESULT_FIELD_PREFIX.length)),
				results = scalarResults.get(object.id);
			if (index == null || results == null)
				throw new InternalError('Missing scalar Wasm call result $fieldName');
			var resultIndex:Int = index;
			if (resultIndex < 0 || resultIndex >= results.length)
				throw new InternalError('Missing scalar Wasm call result $fieldName');
			return [LocalGet(results[resultIndex]), LocalSet(destination)];
		}
		if (fieldName == compiler.ir.IrReceiverCheck.CHECK_FIELD)
			return [LocalGet(objectLocal), I32Load(0), LocalSet(destination)];
		var field = objectField(object, fieldName);
		if (field.nativeLayout != null) {
			if (field.nativeLayout.inlineRecord)
				return inlineRecordGet(field, destination, objectLocal);
			return nativeFieldGet(field, destination, objectLocal);
		}
		if (field.scalarStorage != null) {
			var storage = field.scalarStorage,
				read:Array<WasmInstruction> = [];
			if (((switch (IrTypeTools.valueType(field.type)) {
				case I32, EnumTag(_): true;
				default: false;
			}) || (switch (IrTypeTools.valueType(field.type)) {
				case Bool: true;
				default: false;
			})) && storage.size == 1)
				read = [storage.signed ? I32Load8S(field.offset) : I32Load8U(field.offset)];
			else if ((switch (IrTypeTools.valueType(field.type)) {
				case I32: true;
				default: false;
			}) && storage.size == 2)
				read = [storage.signed ? I32Load16S(field.offset) : I32Load16U(field.offset)];
			else if ((switch (IrTypeTools.valueType(field.type)) {
				case I64: true;
				default: false;
			}) && storage.size == 4)
				read = [I32Load(field.offset), storage.signed ? I64ExtendI32S : I64ExtendI32U];
			else if ((switch (IrTypeTools.valueType(field.type)) {
				case F32: true;
				default: false;
			}) && storage.size == 4)
				read = [F32Load(field.offset)];
			else
				read = [load(IrTypeTools.valueType(field.type), field.offset)];
			return [LocalGet(objectLocal)].concat(read).concat([LocalSet(destination)]);
		}
		return [LocalGet(objectLocal), load(IrTypeTools.valueType(field.type), field.offset), LocalSet(destination)];
	}

	public function runtimeFunction(name:String):Int
		return runtime.runtimeFunction(name);

	public function hasScalarCall(name:String):Bool {
		var abi = scalarAbi;
		if (abi == null)
			return false;
		var id = compiler.core.Symbol.SymbolTable.known(name);
		return !id.isNone() && abi.signatures.exists(id);
	}

	public function hasScalarClosure(type:IrType):Bool {
		var abi = scalarAbi;
		if (abi == null)
			return false;
		var id = compiler.core.Symbol.SymbolTable.known(IrTypeIdentity.text(type));
		return !id.isNone() && abi.scalarClosures.exists(id);
	}

	public function scalarClosureCall(type:IrType, staticType:Int, instanceType:Int, closureLocal:Int, output:IrValue,
			outputLocal:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		var abi = scalarAbi;
		if (abi == null)
			throw new InternalError("Missing scalar ABI");
		var results:Array<Int> = [];
		if (abi.isValue(output.type)) {
			var stored = scalarResults.get(output.id);
			if (stored == null)
				throw new InternalError("Missing scalar closure result locals");
			results = stored;
		} else if ((switch (output.type) {
			case Void: false;
			default: true;
		}))
			results.push(outputLocal);
		var body:Array<WasmInstruction> = [LocalGet(closureLocal), I32Const(1), I32And, If(null)];
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body = body.concat([
			LocalGet(closureLocal),
			I32Const(-2),
			I32And,
			I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET),
			CallIndirect(staticType)
		]);
		var index = results.length - 1;
		while (index >= 0) {
			body.push(LocalSet(results[index]));
			index--;
		}
		body = body.concat([Else, LocalGet(closureLocal), I32Load(WasmLayout.CLOSURE_RECEIVER_OFFSET)]);
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body = body.concat([
			LocalGet(closureLocal),
			I32Load(WasmLayout.CLOSURE_FUNCTION_OFFSET),
			CallIndirect(instanceType)
		]);
		index = results.length - 1;
		while (index >= 0) {
			body.push(LocalSet(results[index]));
			index--;
		}
		body.push(End);
		return body;
	}

	public function nullTest(type:IrType):WasmInstruction
		return I32Eqz;

	/** A reference is an address: identity is equality of addresses. */
	// Null and a tagged integer (low bit set) are no object; any other value has its type id first.
	public function exactTypeTest(valueLocal:Int, typeLocal:Int, outputLocal:Int):Array<WasmInstruction>
		return [
			I32Const(0),
			LocalSet(outputLocal),
			LocalGet(valueLocal),
			I32Eqz,
			I32Eqz,
			LocalGet(valueLocal),
			I32Const(1),
			I32And,
			I32Eqz,
			I32And,
			If(null),
			LocalGet(valueLocal),
			I32Load(0),
			LocalGet(typeLocal),
			I32Eq,
			LocalSet(outputLocal),
			End
		];

	// Null and a tagged integer are no object; any other value has its type id first, a class's in the classes' range.
	public function objectClassId(valueLocal:Int, outputLocal:Int):Array<WasmInstruction>
		return [
			I32Const(-1),
			LocalSet(outputLocal),
			LocalGet(valueLocal),
			I32Eqz,
			I32Eqz,
			LocalGet(valueLocal),
			I32Const(1),
			I32And,
			I32Eqz,
			I32And,
			If(null),
			LocalGet(valueLocal),
			I32Load(0),
			I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
			I32Sub,
			LocalTee(outputLocal),
			I32Const(layout.runtimeTypeIds.classHashes.length),
			I32LtU,
			I32Eqz,
			If(null),
			I32Const(-1),
			LocalSet(outputLocal),
			End,
			End
		];

	public function referenceIdentity(argumentLocals:Array<Int>, outputLocal:Int):Array<WasmInstruction> {
		var result:Array<WasmInstruction> = [for (local in argumentLocals) LocalGet(local)];
		result.push(I32Eq);
		result.push(LocalSet(outputLocal));
		return result;
	}

	public function nullEquality(otherLocal:Int, outputLocal:Int):Null<Array<WasmInstruction>>
		return null;

	/** An address occupies a lane as it is. */
	public function referenceLane(type:IrType, unpack:Bool):Array<WasmInstruction>
		return [];

	/** A scalar-ABI method that leaves with a pending exception hands back its receiver state; other scalar functions return zeros. */
	public function pendingExceptionReturn(ir:IrBody, locals:Map<Int, Int>, exception:Int,
			takeException:Array<WasmInstruction>):Null<Array<WasmInstruction>> {
		var signature = scalarSignature(ir.name);
		if (signature == null)
			return null;
		if (signature.throwsReceiver)
			return takeException.concat(scalarExceptionResult(ir, locals, exception));
		var result:Array<WasmInstruction> = [];
		for (type in scalarReturnTypes(signature))
			for (instruction in zeroValue(type))
				result.push(instruction);
		return result;
	}

	public function staticClosureDescriptor(name:String, type:IrType):Null<Int>
		return staticClosureDescriptors.get(WasmLinearClosureAdapters.staticDescriptorKey(name, type));

	public function closureCastName(type:IrType):Null<String>
		return closureAdapters == null ? null : closureAdapters.castName(type);

	public function closureSignatureId(type:IrType):Null<Int>
		return closureAdapters == null ? null : closureAdapters.signatureId(type);

	/** Shared lowering reads and advances an iterator in linear memory itself. */
	public function valueIterator(advance:Bool, iterator:IrValue, destination:Int, iteratorLocal:Int):WasmLoweringResult
		return UseDefault;

	/** This representation is its own interop representation, which already had the call. */
	public function runtimeCallFallback(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult
		return UseDefault;

	public function scalarSignature(name:String):Null<WasmScalarSignature> {
		var abi = scalarAbi;
		if (abi == null)
			return null;
		var id = compiler.core.Symbol.SymbolTable.known(name);
		return id.isNone() ? null : abi.signatures.get(id);
	}

	public function scalarReturnTypes(signature:WasmScalarSignature):Array<IrType> {
		var abi = scalarAbi;
		if (abi == null)
			throw new InternalError("Missing scalar ABI");
		return abi.resultTypes(signature);
	}

	public function scalarExceptionResult(ir:IrBody, locals:Map<Int, Int>, exception:Int):Array<WasmInstruction> {
		var abi = scalarAbi, signature = scalarSignature(ir.name);
		if (abi == null)
			throw new InternalError("Missing scalar ABI");
		if (signature == null || !signature.throwsReceiver || allocateLocal == null)
			throw new InternalError('Invalid scalar exception return "${ir.name}"');
		var receiver:Null<IrValue> = scalarReceiver(ir, signature.receiverId);
		if (receiver == null)
			throw new InternalError('Scalar method "${ir.name}" has no receiver state');
		var name = switch receiver.type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: throw new InternalError("Invalid scalar receiver");
		}, candidate = scalarLocals == null ? null : scalarLocals.get(receiver), result:Array<WasmInstruction> = [];
		for (field in physicalFields(name)) {
			if (candidate != null)
				result.push(LocalGet(requiredScalarField(candidate.fields, field.name)));
			else {
				var alloc = allocateLocal;
				if (alloc == null)
					throw new InternalError('Scalar method "${ir.name}" requires function locals');
				var local = alloc(valueType(field.type));
				for (instruction in fieldGet(receiver, field.name, local, requiredScalarValue(locals, receiver.id)))
					result.push(instruction);
				result.push(LocalGet(local));
			}
		}
		if ((switch (signature.result) {
			case Void: false;
			default: true;
		}))
			for (type in abi.valueTypes(signature.result))
			for (instruction in zeroValue(type))
			result.push(instruction);
		result.push(LocalGet(exception));
		result.push(I32Const(1));
		return result;
	}

	/** Preserve an inline receiver's writes when its method throws across the scalar ABI. */
	public function scalarExceptionWrapper(ir:IrBody, body:Array<WasmInstruction>, locals:Map<Int, Int>,
			tag:Null<Int>,
			cleanup:Array<WasmInstruction>):Null<Array<WasmInstruction>> {
		var abi = scalarAbi;
		if (abi == null)
			return null;
		var irId = compiler.core.Symbol.SymbolTable.known(ir.name);
		var signature = irId.isNone() ? null : abi.signatures.get(irId);
		if (signature == null || !signature.throwsReceiver)
			return null;
		if (tag == null)
			return null;
		if (allocateLocal == null)
			throw new InternalError('Scalar method "${ir.name}" requires function locals');
		var exception = allocateLocal(valueType(Dyn)),
			result:Array<WasmInstruction> = [Try(null)];
		for (instruction in body)
			result.push(instruction);
		result.push(Catch(tag));
		result.push(LocalSet(exception));
		for (instruction in cleanup)
			result.push(instruction);
		for (instruction in scalarExceptionResult(ir, locals, exception))
			result.push(instruction);
		result.push(Return);
		result.push(End);
		result.push(Unreachable);
		return result;
	}

	public function scalarCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>,
			functionIndex:Int):Array<WasmInstruction> {
		var abi = scalarAbi;
		if (abi == null)
			throw new InternalError("Missing scalar ABI");
		var id = compiler.core.Symbol.SymbolTable.known(name);
		var signature = id.isNone() ? null : abi.signatures.get(id),
			body:Array<WasmInstruction> = [for (local in argumentLocals) LocalGet(local)];
		if (signature == null || allocateLocal == null)
			throw new InternalError('Missing scalar call signature "$name"');
		body.push(Call(functionIndex));
		if (signature.mutatesReceiver || abi.isValue(signature.result)) {
			var locals = scalarResults.get(output.id);
			if (locals == null)
				throw new InternalError('Missing scalar result locals for "$name"');
			var index = locals.length - 1;
			while (index >= 0) {
				body.push(LocalSet(locals[index]));
				index--;
			}
		} else if ((switch (output.type) {
			case Void: false;
			default: true;
		}))
			body.push(LocalSet(outputLocal));
		return body;
	}

	public function hasScalarVirtual(receiver:IrType, method:String):Bool {
		var abi = scalarAbi;
		if (abi == null)
			return false;
		var id = compiler.core.Symbol.SymbolTable.known(WasmScalarAbi.virtualKey(receiver, method));
		return !id.isNone() && abi.scalarVirtuals.exists(id);
	}

	public function scalarVirtualCall(receiver:IrValue, method:String, receiverLocal:Int, output:IrValue,
			outputLocal:Int, arguments:Array<IrValue>,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		var abi = scalarAbi;
		if (abi == null)
			throw new InternalError("Missing scalar ABI");
		var vId = compiler.core.Symbol.SymbolTable.known(WasmScalarAbi.virtualKey(receiver.type, method));
		var virtual = vId.isNone() ? null : abi.scalarVirtuals.get(vId);
		if (virtual == null || allocateLocal == null)
			throw new InternalError('Missing scalar virtual method "$method"');
		var results:Array<Int> = [];
		if (abi.isValue(virtual.signature.result)) {
			var existing = scalarResults.get(output.id);
			if (existing == null)
				throw new InternalError('Missing scalar virtual result locals for "$method"');
			results = existing;
		} else if ((switch (virtual.signature.result) {
			case Void: false;
			default: true;
		}))
			results.push(outputLocal);
		var body:Array<WasmInstruction> = [];
		for (index in 0...virtual.targets.length) {
			var target = virtual.targets[index],
				functionIndex = runtime.functions.get(target.clone);
			if (functionIndex == null)
				throw new InternalError('Missing scalar virtual target "${target.clone}"');
			body.push(LocalGet(receiverLocal));
			body.push(I32Load(0));
			body.push(I32Const(layout.runtimeTypeIds.id(Obj(SymbolTable.intern(target.typeName)))));
			body.push(I32Eq);
			body.push(If(null));
			body.push(LocalGet(receiverLocal));
			for (local in argumentLocals)
				body.push(LocalGet(local));
			body.push(Call(functionIndex));
			var resultIndex = results.length - 1;
			while (resultIndex >= 0) {
				body.push(LocalSet(results[resultIndex]));
				resultIndex--;
			}
			body.push(Else);
		}
		body.push(Unreachable);
		for (_ in virtual.targets)
			body.push(End);
		return body;
	}

	public function fieldSet(object:IrValue, fieldName:String, objectLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var field = objectField(object, fieldName);
		if (field.nativeLayout != null) {
			if (field.nativeLayout.inlineRecord)
				return inlineRecordSet(field, objectLocal, valueLocal);
			return nativeFieldSet(field, objectLocal, valueLocal);
		}
		var valueName = switch IrTypeTools.valueType(field.type) {
			case Obj(nameSym) if (valueObjects.exists(nameSym.name())): var name = nameSym.name();
				name;
			default: null;
		};
		if (valueName != null)
			return assignValueField([LocalGet(objectLocal)], field.offset, [LocalGet(valueLocal)], valueName, []);
		var body:Array<WasmInstruction> = [LocalGet(objectLocal), LocalGet(valueLocal)],
			scalar = field.scalarStorage;
		if (scalar != null) {
			if (((switch (IrTypeTools.valueType(field.type)) {
				case I32, EnumTag(_): true;
				default: false;
			}) || (switch (IrTypeTools.valueType(field.type)) {
				case Bool: true;
				default: false;
			})) && scalar.size == 1) {
				body.push(I32Store8(field.offset));
				return body;
			} else if ((switch (IrTypeTools.valueType(field.type)) {
				case I32: true;
				default: false;
			}) && scalar.size == 2) {
				body.push(I32Store16(field.offset));
				return body;
			} else if ((switch (IrTypeTools.valueType(field.type)) {
				case I64: true;
				default: false;
			}) && scalar.size == 4) {
				body.push(I32WrapI64);
				body.push(I32Store(field.offset));
				return body;
			} else if ((switch (IrTypeTools.valueType(field.type)) {
				case F32: true;
				default: false;
			}) && scalar.size == 4) {
				body.push(F32Store(field.offset));
				return body;
			}
		}
		body.push(store(IrTypeTools.valueType(field.type), field.offset));
		return body;
	}

	/** Keep each embedded value place stable when a whole value is assigned to its field. */
	function assignValueField(parent:Array<WasmInstruction>, offset:Int, source:Array<WasmInstruction>, name:String,
			visiting:Array<String>):Array<WasmInstruction> {
		if (visiting.indexOf(name) >= 0)
			throw new InternalError('Cyclic inline Wasm value "$name"');
		var destination = parent.concat([I32Load(offset)]),
			result = destination.concat([I32Eqz]);
		// A zero source is an uninitialized value. Keep the existing null representation.
		result = result.concat(source).concat([I32Eqz, I32Or, If(null)]);
		result = result.concat(parent).concat(source).concat([I32Store(offset), Else]);
		var next = visiting.concat([name]);
		for (field in layout.object(name).fields) {
			var childName = switch IrTypeTools.valueType(field.type) {
				case Obj(childSym) if (valueObjects.exists(childSym.name())): var child = childSym.name();
					child;
				default: null;
			};
			if (childName != null)
				result = result.concat(assignValueField(destination, field.offset,
					source.concat([I32Load(field.offset)]), childName, next));
			else
				result = result.concat(destination).concat(source).concat([
					load(IrTypeTools.valueType(field.type), field.offset),
					store(IrTypeTools.valueType(field.type), field.offset)
				]);
		}
		result.push(End);
		return result;
	}

	function nativeFieldGet(field:WasmFieldLayout, destination:Int, objectLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Flat Wasm field "${field.name}" is missing layout metadata');
		var body = flatFieldBase(objectLocal, native.offset),
			load:Array<WasmInstruction> = [];
		if ((switch (IrTypeTools.valueType(field.type)) {
			case I32: true;
			default: false;
		}) && native.size == 1)
			load = [native.signed ? I32Load8S(0) : I32Load8U(0)];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case Bool: true;
			default: false;
		}) && native.size == 1)
			load = [I32Load8U(0)];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I32: true;
			default: false;
		}) && native.size == 2)
			load = [native.signed ? I32Load16S(0) : I32Load16U(0)];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		}) && native.size == 4)
			load = [I32Load(0), native.signed ? I64ExtendI32S : I64ExtendI32U];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case F32: true;
			default: false;
		}) && native.size == 4)
			load = [F32Load(0)];
		else if (((switch (IrTypeTools.valueType(field.type)) {
			case I32, EnumTag(_): true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case Bool: true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case RawPtr: true;
			default: false;
		})) && native.size == 4)
			load = [I32Load(0)];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		}) && native.size == 8)
			load = [I64Load(0)];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case F64: true;
			default: false;
		}) && native.size == 8)
			load = [F64Load(0)];
		else
			throw new InternalError('Unsupported flat Wasm field storage ${native.size} bytes for ${compiler.ir.IrTypeIdentity.text(IrTypeTools.valueType(field.type))}');
		return body.concat(load).concat([LocalSet(destination)]);
	}

	function nativeFieldSet(field:WasmFieldLayout, objectLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Flat Wasm field "${field.name}" is missing layout metadata');
		var body:Array<WasmInstruction> = flatFieldBase(objectLocal, native.offset).concat([LocalGet(valueLocal)]);
		if (((switch (IrTypeTools.valueType(field.type)) {
			case I32, EnumTag(_): true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case Bool: true;
			default: false;
		})) && native.size == 1)
			body.push(I32Store8(0));
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I32: true;
			default: false;
		}) && native.size == 2)
			body.push(I32Store16(0));
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		}) && native.size == 4)
			body = body.concat([I32WrapI64, I32Store(0)]);
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case F32: true;
			default: false;
		}) && native.size == 4)
			body = body.concat([F32Store(0)]);
		else if (((switch (IrTypeTools.valueType(field.type)) {
			case I32, EnumTag(_): true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case Bool: true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case RawPtr: true;
			default: false;
		})) && native.size == 4)
			body.push(I32Store(0));
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		}) && native.size == 8)
			body.push(I64Store(0));
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case F64: true;
			default: false;
		}) && native.size == 8)
			body.push(F64Store(0));
		else
			throw new InternalError('Unsupported flat Wasm field storage ${native.size} bytes for ${compiler.ir.IrTypeIdentity.text(IrTypeTools.valueType(field.type))}');
		return body;
	}

	function inlineRecordGet(field:WasmFieldLayout, destination:Int, objectLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Inline flat Wasm field "${field.name}" is missing layout metadata');
		var childName = switch IrTypeTools.valueType(field.type) {
			case Obj(nameSym): var name = nameSym.name();
				name;
			case _: throw new InternalError('Inline flat Wasm field "${field.name}" is not a source struct');
		};
		var body = newObject(childName, destination);
		body.push(LocalGet(destination));
		body = body.concat(flatViewOwner(objectLocal));
		body.push(I32Store(4));
		body.push(LocalGet(destination));
		body = body.concat(flatViewOffset(objectLocal, native.offset));
		body.push(I32Store(8));
		return body;
	}

	function inlineRecordSet(field:WasmFieldLayout, objectLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Inline flat Wasm field "${field.name}" is missing layout metadata');
		var body:Array<WasmInstruction> = [];
		for (offset in 0...native.size) {
			body = body.concat(flatFieldBase(objectLocal, native.offset));
			body = body.concat(flatFieldBase(valueLocal, 0));
			body = body.concat([I32Load8U(offset), I32Store8(offset)]);
		}
		return body;
	}

	function flatFieldBase(objectLocal:Int, fieldOffset:Int):Array<WasmInstruction> {
		return [
			LocalGet(objectLocal),
			I32Load(4),
			If(I32),
			LocalGet(objectLocal),
			I32Load(4),
			LocalGet(objectLocal),
			I32Load(8),
			I32Add,
			Else,
			LocalGet(objectLocal),
			End,
			I32Const(WasmLayout.FLAT_HEADER_SIZE),
			I32Add,
			I32Const(fieldOffset),
			I32Add
		];
	}

	function flatViewOwner(objectLocal:Int):Array<WasmInstruction> {
		return [
			LocalGet(objectLocal),
			I32Load(4),
			If(I32),
			LocalGet(objectLocal),
			I32Load(4),
			Else,
			LocalGet(objectLocal),
			End
		];
	}

	function flatViewOffset(objectLocal:Int, fieldOffset:Int):Array<WasmInstruction> {
		return [
			LocalGet(objectLocal),
			I32Load(4),
			If(I32),
			LocalGet(objectLocal),
			I32Load(8),
			Else,
			I32Const(0),
			End,
			I32Const(fieldOffset),
			I32Add
		];
	}

	public function toDynamic(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult
		return UseDefault;

	public function safeCast(output:IrValue, value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult
		return switch output.type {
			// A value becomes a structure unchecked, as in Haxe: its accesses read it by name when it is not the record.
			case Structure(_): [LocalGet(valueLocal), LocalSet(destination)];
			default: UseDefault;
		};

	public function toVirtual(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult
		return UseDefault;

	public function classId(value:IrValue, destination:Int, valueLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(valueLocal),
			I32Load(0),
			I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
			I32Sub,
			LocalSet(destination)
		];

	// Every object is the same address whatever its static type.
	public function exactCast(output:IrValue, destination:Int, valueLocal:Int):Array<WasmInstruction>
		return [LocalGet(valueLocal), LocalSet(destination)];

	public function equal(output:Int, left:IrValue, right:IrValue, leftLocal:Int,
			rightLocal:Int):Array<WasmInstruction> {
		var identity = runtime.functions.get(WasmClosureIdentity.FUNCTION);
		if (identity != null && (isClosureType(left.type) || isClosureType(right.type)))
			return [LocalGet(leftLocal), Call(identity), LocalGet(rightLocal), Call(identity), I32Eq, LocalSet(output)];
		var instruction = switch left.type {
			case I64: I64Eq;
			case F32: F32Eq;
			case F64: F64Eq;
			default: I32Eq;
		};
		return [LocalGet(leftLocal), LocalGet(rightLocal), instruction, LocalSet(output)];
	}

	public function dynamicEqual(output:Int, leftLocal:Int, rightLocal:Int):WasmLoweringResult
		return UseDefault;

	static function isClosureType(type:IrType):Bool
		return switch type {
			case Function(_, _): true;
			case Nullable(inner): isClosureType(inner);
			default: false;
		};

	public function lowerRuntimeCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		if (name == "__wasm_memory_load_i32") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case I32: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm runtime memory.load i32 signature");
			return [LocalGet(argumentLocals[0]), I32Load(0), LocalSet(outputLocal)];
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
				throw new InternalError("Invalid Wasm FloatBits.toInt64 signature");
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
				throw new InternalError("Invalid Wasm FloatBits.fromInt64 signature");
			return [LocalGet(argumentLocals[0]), F64ReinterpretI64, LocalSet(outputLocal)];
		}
		return UseDefault;
	}

	public function lowerCNativeCall(native:IrCNative, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>, importIndex:Int,
			pointerLengthImportIndex:Int, pointerReleaseImportIndex:Int):WasmLoweringResult {
		var abi = WasmCAbi.of(native), fixed = native.fixedResult;
		if (!abi.adjustsCall() && (switch (native.result) {
			case Bytes: false;
			default: true;
		}))
			return UseDefault;
		var body:Array<WasmInstruction> = [];
		if (fixed == null) {
			pushNativeArguments(body, abi, arguments, argumentLocals);
			body.push(Call(importIndex));
			body = body.concat(abi.raiseResult());
			if ((switch (native.result) {
				case Bytes: true;
				default: false;
			}))
				body.push(Call(runtime.runtimeFunction("__haxeon_cstring_copy")));
			if (outputLocal >= 0)
				body.push(LocalSet(outputLocal));
			return body;
		}
		if ((switch (native.result) {
			case ManagedBytes: false;
			default: true;
		}) || outputLocal < 0)
			throw new InternalError('Linear Wasm C native "${native.name}" has an invalid fixed aggregate result contract');
		var allocationSize = WasmLayout.STRING_DATA_OFFSET + fixed.size;
		// The record result lands in a managed Bytes value that the generated HXI wrapper then attaches the
		// projected fixed-layout record to. The native either returns its single scalar, stored here, or
		// writes the record through the pointer it receives first.
		body.push(I32Const(allocationSize));
		body.push(Call(allocator));
		body.push(LocalSet(outputLocal));
		for (field in [
			{offset: 0, value: layout.runtimeTypeIds.id(ManagedBytes)},
			{offset: WasmLayout.STRING_LENGTH_OFFSET, value: fixed.size},
			{offset: WasmLayout.ARRAY_CAPACITY_OFFSET, value: fixed.size}
		]) {
			body.push(LocalGet(outputLocal));
			body.push(I32Const(field.value));
			body.push(I32Store(field.offset));
		}
		body.push(LocalGet(outputLocal));
		body.push(I32Const(WasmLayout.STRING_DATA_OFFSET));
		body.push(I32Add);
		pushNativeArguments(body, abi, arguments, argumentLocals);
		body.push(Call(importIndex));
		if (abi.directResult != null)
			body.push(abi.directResult.store);
		return body;
	}

	function pushNativeArguments(body:Array<WasmInstruction>, abi:WasmCAbi, arguments:Array<IrValue>,
			argumentLocals:Array<Int>):Void {
		for (index in 0...arguments.length) {
			nativeArgument(body, arguments[index], argumentLocals[index]);
			for (instruction in abi.lowerArgument(index))
				body.push(instruction);
		}
	}

	public function arrayGet(array:IrValue, index:IrValue, destination:Int, arrayLocal:Int,
			indexLocal:Int):WasmLoweringResult
		return UseDefault;

	public function arraySet(array:IrValue, index:IrValue, value:IrValue, arrayLocal:Int, indexLocal:Int,
			valueLocal:Int):WasmLoweringResult
		return UseDefault;

	public function arraySize(array:IrValue, destination:Int, arrayLocal:Int):WasmLoweringResult
		return UseDefault;

	public function arrayFromData(element:IrType, length:Int, dataIndex:Int, destination:Int):WasmLoweringResult
		return UseDefault;

	public function iteratorNew(array:IrValue, destination:Int, arrayLocal:Int):WasmLoweringResult
		return UseDefault;

	public function iteratorHasNext(iterator:IrValue, destination:Int, iteratorLocal:Int):WasmLoweringResult
		return UseDefault;

	public function iteratorNext(iterator:IrValue, output:IrValue, destination:Int,
			iteratorLocal:Int):WasmLoweringResult
		return UseDefault;

	public function makeEnum(typeName:String, constructor:Int, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):WasmLoweringResult
		return UseDefault;

	public function enumIndex(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult
		return UseDefault;

	public function enumField(value:IrValue, constructor:Int, field:Int, destination:Int,
			valueLocal:Int):WasmLoweringResult
		return UseDefault;

	function objectField(object:IrValue, name:String):WasmFieldLayout {
		return switch object.type {
			case Obj(objectNameSym): var objectName = objectNameSym.name();
				layout.field(objectName, name);
			default: throw new InternalError('Wasm field access requires an object reference, got ${compiler.ir.IrTypeIdentity.text(object.type)}');
		};
	}

	static function load(type:IrType, offset:Int):WasmInstruction
		return switch type {
			case I64: I64Load(offset);
			case F32: F32Load(offset);
			case F64: F64Load(offset);
			default: I32Load(offset);
		};

	static function store(type:IrType, offset:Int):WasmInstruction
		return switch type {
			case I64: I64Store(offset);
			case F32: F32Store(offset);
			case F64: F64Store(offset);
			default: I32Store(offset);
		};

	function nativeArgument(body:Array<WasmInstruction>, argument:IrValue, argumentLocal:Int):Void {
		body.push(LocalGet(argumentLocal));
		switch argument.type {
			case Bytes, ManagedBytes:
				body.push(Call(runtime.runtimeFunction("__haxeon_bytes_data_pointer")));
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.HX_BYTES):
				body.push(I32Const(WasmLayout.STRING_DATA_OFFSET));
				body.push(I32Add);
			case _:
		}
	}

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

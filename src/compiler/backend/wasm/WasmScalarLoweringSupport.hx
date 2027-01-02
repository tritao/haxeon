package compiler.backend.wasm;

import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.lower.WasmScalarLocals;
import compiler.backend.wasm.lower.WasmScalarLocals.WasmScalarLocal;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.backend.wasm.runtime.WasmScalarAbi.WasmScalarSignature;
import compiler.backend.wasm.runtime.WasmScalarAbi.WasmScalarVirtual;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObjectField;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBody;
import compiler.ir.IrFieldStorage;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;

/**
 * Shared scalar-ABI, scalar-local, and model-representation instruction builders for Wasm32
 * (`linear/WasmLinearRepresentation.hx`) and Wasm GC (`gc/WasmGcRepresentation.hx`).
 */
class WasmScalarLoweringSupport {
	/** Whether `type` is a function (or nullable function) type whose equality uses closure identity. */
	public static function isClosureType(type:IrType):Bool
		return switch type {
			case Function(_, _): true;
			case Nullable(inner): isClosureType(inner);
			default: false;
		};

	/** The value object `ir` makes with id `id` (a scalar method's receiver state), or null when it makes none. */
	public static function scalarReceiver(ir:IrBody, id:Int):Null<IrValue> {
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

	/** Narrows a sub-register scalar value on the stack to the declared/native storage width of `field`. */
	public static function appendFieldNarrowing(body:Array<WasmInstruction>, field:IrObjectField):Void {
		var storage = IrFieldStorage.scalar(field.type, field.nativeLayout),
			held = IrTypeTools.valueType(field.type);
		if (held.match(F32) || storage == null)
			return;
		var bits = switch held {
			case I32: 32;
			case I64: 64;
			default: 0;
		};
		if (bits > 0 && storage.size > 0 && storage.size * 8 < bits) {
			var shift = bits - storage.size * 8;
			body.push(bits == 64 ? I64Const(shift) : I32Const(shift));
			body.push(bits == 64 ? I64Shl : I32Shl);
			body.push(bits == 64 ? I64Const(shift) : I32Const(shift));
			body.push(bits == 64 ? (storage.signed ? I64ShrS : I64ShrU) : (storage.signed ? I32ShrS : I32ShrU));
		}
	}

	public static function requiredFieldLocal(fields:Map<String, Int>, name:String):Int {
		var local = fields.get(name);
		if (local == null)
			throw new InternalError('Missing scalar field "$name"');
		return local;
	}

	public static function requiredValueLocal(locals:Map<Int, Int>, id:Int):Int {
		var local = locals.get(id);
		if (local == null)
			throw new InternalError('Missing scalar value $id');
		return local;
	}

	/** Lowers `ValueInit`, `FieldGet`, or `FieldSet` against non-escaping scalar locals, or returns null. */
	public static function lowerScalarLocal(scalarLocals:Null<WasmScalarLocals>, ir:IrBody, row:Int,
			locals:Map<Int, Int>, zeroValue:(IrType) -> Array<WasmInstruction>,
			resolveField:(WasmScalarLocal, String) -> IrObjectField):Null<Array<WasmInstruction>> {
		if (scalarLocals == null)
			return null;
		return switch ir.opcode(row) {
			case IrOpcode.ValueInit:
				var out = ir.value(ir.output(row)),
					candidate = scalarLocals.get(out);
				if (candidate == null) null;
				else {
					var body:Array<WasmInstruction> = [];
					for (field in candidate.declarations) {
						for (instruction in zeroValue(field.type))
							body.push(instruction);
						body.push(LocalSet(requiredFieldLocal(candidate.fields, field.name)));
					}
					body;
				}
			case IrOpcode.FieldGet:
				var out = ir.value(ir.output(row)),
					owner = ir.value(ir.operand(row, 0)),
					name = ir.symbol(row).name,
					candidate = scalarLocals.get(owner);
				if (candidate == null) null;
				else if (name == IrSymbol.CHECK_FIELD) [];
				else [
					LocalGet(requiredFieldLocal(candidate.fields, name)),
					LocalSet(requiredValueLocal(locals, out.id))
				];
			case IrOpcode.FieldSet:
				var owner = ir.value(ir.operand(row, 0)),
					name = ir.symbol(row).name,
					value = ir.value(ir.operand(row, 1)),
					candidate = scalarLocals.get(owner);
				if (candidate == null) null;
				else {
					var body:Array<WasmInstruction> = [LocalGet(requiredValueLocal(locals, value.id))];
					appendFieldNarrowing(body, resolveField(candidate, name));
					body.push(LocalSet(requiredFieldLocal(candidate.fields, name)));
					body;
				}
			default: null;
		};
	}

	/** Pops multi-value Wasm call results from top-of-stack into `locals` in reverse order. */
	public static function appendStoreLocalsReverse(body:Array<WasmInstruction>, locals:Array<Int>):Void {
		var index = locals.length - 1;
		while (index >= 0) {
			body.push(LocalSet(locals[index]));
			index--;
		}
	}

	public static function hasScalarCall(signatures:Null<SymbolMap<WasmScalarSignature>>, name:String):Bool {
		if (signatures == null)
			return false;
		var id = SymbolTable.known(name);
		return !id.isNone() && signatures.exists(id);
	}

	public static function hasScalarClosure(scalarClosures:Null<SymbolMap<Bool>>, type:IrType):Bool {
		if (scalarClosures == null)
			return false;
		var id = SymbolTable.known(IrTypeIdentity.text(type));
		return !id.isNone() && scalarClosures.exists(id);
	}

	public static function hasScalarVirtual(scalarVirtuals:Null<SymbolMap<WasmScalarVirtual>>, receiver:IrType,
			method:String):Bool {
		if (scalarVirtuals == null)
			return false;
		var id = SymbolTable.known(WasmScalarAbi.virtualKey(receiver, method));
		return !id.isNone() && scalarVirtuals.exists(id);
	}

	/** Emits a static-or-instance `call_indirect` dispatch for a scalar-ABI closure and stores all results. */
	public static function emitScalarClosureCall(staticTest:Array<WasmInstruction>,
			staticTarget:Array<WasmInstruction>, loadReceiver:Array<WasmInstruction>,
			instanceTarget:Array<WasmInstruction>, staticType:Int, instanceType:Int, argumentLocals:Array<Int>,
			resultLocals:Array<Int>):Array<WasmInstruction> {
		var body = staticTest.concat([If(null)]);
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body = body.concat(staticTarget);
		body.push(CallIndirect(staticType));
		appendStoreLocalsReverse(body, resultLocals);
		body.push(Else);
		for (instruction in loadReceiver)
			body.push(instruction);
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body = body.concat(instanceTarget);
		body.push(CallIndirect(instanceType));
		appendStoreLocalsReverse(body, resultLocals);
		body.push(End);
		return body;
	}

	/** Builds the multi-value exception return tuple: receiver fields, zeroed declared result, exception, `1`. */
	public static function emitScalarExceptionResult(ir:IrBody, signature:WasmScalarSignature,
			scalarLocals:Null<WasmScalarLocals>, fields:Array<IrObjectField>, exception:Int,
			loadNonScalarField:(IrValue, IrObjectField) -> Array<WasmInstruction>,
			zeroResult:Array<WasmInstruction>):Array<WasmInstruction> {
		var receiver = scalarReceiver(ir, signature.receiverId);
		if (receiver == null)
			throw new InternalError('Scalar method "${ir.name}" has no receiver state');
		var candidate = scalarLocals == null ? null : scalarLocals.get(receiver),
			result:Array<WasmInstruction> = [];
		for (field in fields) {
			if (candidate != null)
				result.push(LocalGet(requiredFieldLocal(candidate.fields, field.name)));
			else
				for (instruction in loadNonScalarField(receiver, field))
					result.push(instruction);
		}
		for (instruction in zeroResult)
			result.push(instruction);
		result.push(LocalGet(exception));
		result.push(I32Const(1));
		return result;
	}

	/** Wraps `body` in `try ... catch(tag) ... return ... end; unreachable` for throwing scalar-ABI methods. */
	public static function emitScalarExceptionWrapper(body:Array<WasmInstruction>, tag:Int, exception:Int,
			cleanup:Array<WasmInstruction>, exceptionResult:Array<WasmInstruction>):Array<WasmInstruction> {
		var result:Array<WasmInstruction> = [Try(null)];
		for (instruction in body)
			result.push(instruction);
		result.push(Catch(tag));
		result.push(LocalSet(exception));
		for (instruction in cleanup)
			result.push(instruction);
		for (instruction in exceptionResult)
			result.push(instruction);
		result.push(Return);
		result.push(End);
		result.push(Unreachable);
		return result;
	}

	/**
	 * Converts a raw object type id already on the stack into its dense class id in `outputLocal`, or `-1` when the
	 * type id lies outside `[CLASS_BASE, CLASS_BASE + classCount)`.
	 */
	public static function emitObjectClassIdClamp(outputLocal:Int, classCount:Int):Array<WasmInstruction>
		return [
			I32Const(WasmTypeIdPlan.CLASS_BASE),
			I32Sub,
			LocalTee(outputLocal),
			I32Const(classCount),
			I32LtU,
			I32Eqz,
			If(null),
			I32Const(-1),
			LocalSet(outputLocal),
			End
		];

	/**
	 * O(1) subtype check for an object whose dense class id is already in `classIdLocal` (in `[0, classCount)`):
	 * answers class-id targets via `loadSubtreeEnd(testedLocal)` and interface / unindexed-class targets via
	 * `WasmModuleSupport.classIdTests`, returning `0` otherwise.
	 */
	public static function emitClassSubtreeTests(program:IrProgram, module:WasmModule, classIdLocal:Int,
			typeLocal:Int, testedLocal:Int, classCount:Int,
			loadSubtreeEnd:(Int) -> Array<WasmInstruction>):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [
			LocalGet(typeLocal),
			I32Const(WasmTypeIdPlan.CLASS_BASE),
			I32Sub,
			LocalTee(testedLocal),
			I32Const(classCount),
			I32LtU,
			If(null),
			LocalGet(classIdLocal),
			LocalGet(testedLocal),
			I32Sub
		].concat(loadSubtreeEnd(testedLocal)).concat([
			LocalGet(testedLocal),
			I32Sub,
			I32LtU,
			Return,
			End
		]);
		for (test in WasmModuleSupport.classIdTests(program, module)) {
			body.push(LocalGet(typeLocal));
			body.push(I32Const(test.typeId));
			body.push(I32Eq);
			body.push(If(null));
			WasmModuleSupport.appendClassIdIn(body, classIdLocal, test.ranges);
			body.push(Return);
			body.push(End);
		}
		body.push(I32Const(0));
		body.push(Return);
		return body;
	}
}

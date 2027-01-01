package compiler.backend.wasm;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.runtime.WasmFmod;
import compiler.core.InternalError;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeTools;
import compiler.ir.IrVerifier;

/**
 * Shared backend-agnostic runtime-op and host-import scaffolding for Wasm32 (`linear/`) and Wasm GC (`gc/`).
 *
 * Centralizes host runtime import classification/registration, runtime stub definitions, scalar math and float-bit
 * instruction builders, FNV-1a string hashing, and class-hierarchy discovery without coupling to linear-memory or GC
 * representations.
 */
class WasmRuntimeSupport {
	public static inline final FNV1A_OFFSET_BASIS = -2128831035;
	public static inline final FNV1A_PRIME = 16777619;
	public static inline final MAX_FINITE_F64 = 1.7976931348623157e308;

	public static function isMathImport(symbol:Null<String>):Bool
		return switch symbol {
			case "__math_pow", "__math_cos", "__math_sin", "__math_tan", "__math_atan2", "__math_exp", "__math_log":
				true;
			default:
				false;
		};

	public static function isSystemImport(symbol:Null<String>):Bool
		return switch symbol {
			case "sys_time", "__sys_monotonic_time", "sys_cpu_time", "sys_thread_cpu_time", "sys_process_memory",
				"sys_getpid", "sys_sleep", "sys_get_char", "sys_exit", "native_alloc", "native_free":
				true;
			default:
				false;
		};

	public static function isHostStackNative(symbol:Null<String>):Bool
		return symbol == WasmModuleSupport.HOST_STACK_CAPTURE || symbol == WasmModuleSupport.HOST_STACK_BYTE;

	public static function isHostRuntimeImport(symbol:Null<String>, hostStacks:Bool):Bool
		return isMathImport(symbol) || isSystemImport(symbol) || (hostStacks && isHostStackNative(symbol));

	public static function importModuleName(native:IrNative):String
		return native.library == null || native.library == "" ? "env" : native.library;

	public static function findImportIndex(module:WasmModule, native:IrNative):Null<Int> {
		var importModule = importModuleName(native), importName = native.symbol;
		for (index in 0...module.imports.length) {
			var imported = module.imports[index];
			if (imported.module == importModule && imported.name == importName)
				return index;
		}
		return null;
	}

	public static function addHostRuntimeImport(module:WasmModule, native:IrNative, deduplicate:Bool = false):Int {
		if (deduplicate) {
			var existing = findImportIndex(module, native);
			if (existing != null)
				return existing;
		}
		var parameters = [for (argument in native.arguments) WasmModuleSupport.requireValueType(argument)],
			results:Array<WasmValueType> = switch native.result {
				case Void: [];
				default: [WasmModuleSupport.requireValueType(native.result)];
			};
		return module.addImport(importModuleName(native), native.symbol, {
			parameters: parameters,
			results: results
		});
	}

	/** No-op stub for `__runtime_error_install`: Wasm checks call `std.RuntimeError.raise` directly (ADR 0033). */
	public static function defineRuntimeErrorInstallStub(module:WasmModule, name:String,
			type:WasmFunctionType):Int
		return module.addFunction(new WasmFunction(name, type, [], [Return]));

	/** Zero-returning stub for host stack natives when `CompileOptions.wasmHostStacks` is disabled. */
	public static function defineHostStackStub(module:WasmModule, name:String, type:WasmFunctionType):Int
		return module.addFunction(new WasmFunction(name, type, [], [I32Const(0), Return]));

	/**
	 * When `CompileOptions.wasmHostStacks` is disabled, `std.StackTrace.hostFrames` always sees length 0 from
	 * `hostStackCapture()` and returns its empty `[]`. Folding it before backend reachability keeps the host-stack
	 * parsing helpers (`isCaptureFrame`, `isGeneratedFrame`, `WasmStrings.split`, `BytesBounds`) and their strings out
	 * of the module altogether rather than dropping only the branches after string pooling.
	 */
	public static function stubHostStackFrames(program:IrProgram):Void {
		var hostFramesIndex = -1;
		for (index in 0...program.functions.length)
			if (program.functions[index].name == "std.StackTrace.hostFrames") {
				hostFramesIndex = index;
				break;
			}
		if (hostFramesIndex < 0)
			return;
		var fn = program.functions[hostFramesIndex];
		if (fn.arguments.length != 0)
			return;
		var body = fn.encodedBody();
		// Locate the `hostStackCapture()` call whose result is checked against 0.
		var captureName:Null<String> = null;
		for (native in program.natives)
			if (isHostStackNative(native.symbol) && native.arguments.length == 0) {
				captureName = native.name;
				break;
			}
		if (captureName == null)
			return;
		var entry = 0, term = body.terminatorRow(entry);
		if (term < 0 || body.opcode(term) != IrOpcode.Branch)
			return;
		var cond = body.definingRow(body.operand(term, 0));
		if (cond < 0 || body.opcode(cond) != IrOpcode.Equal)
			return;
		var left = body.definingRow(body.operand(cond, 0)),
			right = body.definingRow(body.operand(cond, 1));
		var isCaptureEqZero = (left >= 0 && body.opcode(left) == IrOpcode.Call
			&& body.symbol(left).name == captureName && right >= 0
			&& body.opcode(right) == IrOpcode.ConstInt && body.aux(right) == 0)
			|| (right >= 0 && body.opcode(right) == IrOpcode.Call
			&& body.symbol(right).name == captureName && left >= 0
			&& body.opcode(left) == IrOpcode.ConstInt && body.aux(left) == 0);
		if (!isCaptureEqZero)
			return;
		var emptyBlock = body.successor(term, 0);
		var emptyTerm = body.terminatorRow(emptyBlock);
		if (emptyTerm < 0 || body.opcode(emptyTerm) != IrOpcode.Return || body.operandCount(emptyTerm) != 1)
			return;
		var retVal = body.operand(emptyTerm, 0);
		var retRow = body.definingRow(retVal);
		if (retRow < 0 || body.opcode(retRow) != IrOpcode.Call)
			return;
		var builder = new compiler.ir.IrBuilder(),
			values:Array<IrValue> = [];
		for (argIndex in 0...body.operandCount(retRow)) {
			var argDef = body.definingRow(body.operand(retRow, argIndex));
			if (argDef < 0)
				return;
			switch body.opcode(argDef) {
				case IrOpcode.ConstInt:
					values.push(builder.constInt(body.aux(argDef)));
				case IrOpcode.TypeValue:
					values.push(builder.typeValue(body.typeOperand(argDef)));
				default:
					return;
			}
		}
		var empty = builder.call(body.symbol(retRow).name, values, fn.result);
		builder.returnValue(empty);
		program.functions[hostFramesIndex] = builder.finish(fn.name, fn.result, fn.kind);
	}

	/** Shared IEEE-754 remainder implementation (`__math_fmod`). */
	public static function defineFmodFunction(module:WasmModule, name:String, type:WasmFunctionType):Int
		return module.addFunction(new WasmFunction(name, type, WasmFmod.locals(), WasmFmod.body()));

	/**
	 * Wasm instructions computing a scalar math or `Std.int(Float)` runtime op onto the stack, or null when `symbol`
	 * is not one.
	 */
	public static function scalarMathExpression(symbol:String, arg0:Int, arg1:Int = -1):Null<Array<WasmInstruction>>
		return switch symbol {
			case "__std_int_f64": [LocalGet(arg0), I32FromF64];
			case "__math_floor": [LocalGet(arg0), F64Floor, I32FromF64];
			case "__math_ceil": [LocalGet(arg0), F64Ceil, I32FromF64];
			case "__math_round": [LocalGet(arg0), F64Const(0.5), F64Add, F64Floor, I32FromF64];
			case "__math_is_finite": [LocalGet(arg0), F64Abs, F64Const(MAX_FINITE_F64), F64Le];
			case "__math_is_nan": [LocalGet(arg0), LocalGet(arg0), F64Eq, I32Eqz];
			case "__math_sqrt": [LocalGet(arg0), F64Sqrt];
			case "__math_abs": [LocalGet(arg0), F64Abs];
			case "__math_min": [LocalGet(arg0), LocalGet(arg1), F64Min];
			case "__math_max": [LocalGet(arg0), LocalGet(arg1), F64Max];
			default: null;
		};

	/** Defines a module function for a scalar math or `Std.int(Float)` op, or returns null when `symbol` is not one. */
	public static function defineScalarMathFunction(module:WasmModule, name:String, symbol:String):Null<Int> {
		var expression = scalarMathExpression(symbol, 0, 1);
		if (expression == null)
			return null;
		var type:WasmFunctionType = switch symbol {
			case "__std_int_f64", "__math_floor", "__math_ceil", "__math_round", "__math_is_finite", "__math_is_nan":
				{parameters: [F64], results: [I32]};
			case "__math_sqrt", "__math_abs":
				{parameters: [F64], results: [F64]};
			case "__math_min", "__math_max":
				{parameters: [F64, F64], results: [F64]};
			default:
				throw new InternalError('Unknown scalar math function "$symbol"');
		};
		return module.addFunction(new WasmFunction(name, type, [], expression.concat([Return])));
	}

	/** Lowers an inline scalar math or `Std.int(Float)` runtime call, or returns `UseDefault`. */
	public static function lowerScalarMathCall(name:String, output:IrValue, arguments:Array<IrValue>,
			outputLocal:Int, argumentLocals:Array<Int>):WasmLoweringResult {
		var binary = name == "__math_min" || name == "__math_max";
		var expression = scalarMathExpression(name, argumentLocals.length > 0 ? argumentLocals[0] : -1,
			argumentLocals.length > 1 ? argumentLocals[1] : -1);
		if (expression == null)
			return UseDefault;
		var expectedResult:IrType = switch name {
			case "__std_int_f64", "__math_floor", "__math_ceil", "__math_round": I32;
			case "__math_is_finite", "__math_is_nan": Bool;
			default: F64;
		};
		var expectedArity = binary ? 2 : 1;
		if (!IrVerifier.sameType(output.type, expectedResult)
			|| arguments.length != expectedArity
			|| argumentLocals.length != expectedArity
			|| !IrVerifier.sameType(arguments[0].type, F64)
			|| (binary && !IrVerifier.sameType(arguments[1].type, F64)))
			throw new InternalError('Invalid Wasm $name signature');
		return expression.concat([LocalSet(outputLocal)]);
	}

	/** Lowers `FloatBits` / `Float32` reinterpret runtime calls shared identically by Linear and GC backends. */
	public static function lowerFloatBitCall(name:String, output:IrValue, arguments:Array<IrValue>,
			outputLocal:Int, argumentLocals:Array<Int>):WasmLoweringResult {
		if (name == "__f32_to_i32_bits" || name == "__float_to_f32_bits") {
			if (!IrVerifier.sameType(output.type, I32)
				|| arguments.length != 1
				|| !IrVerifier.sameType(arguments[0].type, name == "__f32_to_i32_bits" ? F32 : F64)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm Float32 bit conversion signature");
			return [LocalGet(argumentLocals[0])].concat(name == "__float_to_f32_bits" ? [F32DemoteF64] : [])
				.concat([I32ReinterpretF32, LocalSet(outputLocal)]);
		}
		if (name == "__i32_to_f32_bits" || name == "__f32_bits_to_float") {
			if (!IrVerifier.sameType(output.type, name == "__i32_to_f32_bits" ? F32 : F64)
				|| arguments.length != 1
				|| !IrVerifier.sameType(arguments[0].type, I32)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm Float32 bit conversion signature");
			return [LocalGet(argumentLocals[0]), F32ReinterpretI32]
				.concat(name == "__f32_bits_to_float" ? [F64PromoteF32] : [])
				.concat([LocalSet(outputLocal)]);
		}
		if (name == "__f64_to_i64_bits") {
			if (!IrVerifier.sameType(output.type, I64)
				|| arguments.length != 1
				|| !IrVerifier.sameType(arguments[0].type, F64)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm FloatBits.toInt64 signature");
			return [LocalGet(argumentLocals[0]), I64ReinterpretF64, LocalSet(outputLocal)];
		}
		if (name == "__i64_to_f64_bits") {
			if (!IrVerifier.sameType(output.type, F64)
				|| arguments.length != 1
				|| !IrVerifier.sameType(arguments[0].type, I64)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm FloatBits.fromInt64 signature");
			return [LocalGet(argumentLocals[0]), F64ReinterpretI64, LocalSet(outputLocal)];
		}
		return UseDefault;
	}

	/**
	 * FNV-1a byte-hash loop body over `0 ... lengthLocal`, accumulating into `hashLocal` (which must already hold
	 * `FNV1A_OFFSET_BASIS` or is initialized here).
	 */
	public static function emitFnv1aLoop(hashLocal:Int, indexLocal:Int, lengthLocal:Int,
			readByte:(Int) -> Array<WasmInstruction>):Array<WasmInstruction>
		return [
			I32Const(FNV1A_OFFSET_BASIS),
			LocalSet(hashLocal),
			I32Const(0),
			LocalSet(indexLocal),
			Block(null),
			Loop(null),
			LocalGet(indexLocal),
			LocalGet(lengthLocal),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(hashLocal)
		].concat(readByte(indexLocal)).concat([
			I32Xor,
			I32Const(FNV1A_PRIME),
			I32Mul,
			LocalSet(hashLocal),
			LocalGet(indexLocal),
			I32Const(1),
			I32Add,
			LocalSet(indexLocal),
			Br(0),
			End,
			End
		]);

	/** Scans `program.functions` (optionally filtered) for constructed object/enum types and reflection instantiation. */
	public static function collectLiveRuntimeTypes(program:IrProgram,
			?includeFunction:(IrFunction) -> Bool):{
				objects:Map<String, Bool>,
				enums:Map<String, Bool>,
				reflects:Bool
			} {
		var objects:Map<String, Bool> = [], enums:Map<String, Bool> = [], reflects = false;
		for (fn in program.functions) {
			if (includeFunction != null && !includeFunction(fn))
				continue;
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.NewObject, IrOpcode.ValueInit:
						switch IrTypeTools.valueType(body.valueType(body.output(row))) {
							case Obj(nameSym):
								objects.set(nameSym.name(), true);
							default:
						}
					case IrOpcode.MakeEnum:
						switch IrTypeTools.valueType(body.valueType(body.output(row))) {
							case Enum(nameSym):
								enums.set(nameSym.name(), true);
							default:
						}
					case IrOpcode.Call, IrOpcode.CNativeCall:
						var sym = body.symbol(row).name;
						if (sym == "__type_class_create" || sym == "__type_class_create_empty")
							reflects = true;
					default:
				}
		}
		return {objects: objects, enums: enums, reflects: reflects};
	}

	/** Validates a runtime call's output type, argument types, and lowered local count. */
	public static function expectSignature(output:IrValue, arguments:Array<IrValue>, argumentLocals:Array<Int>,
			expectedResult:IrType, expectedArgs:Array<IrType>, message:String):Void {
		if (!IrVerifier.sameType(output.type, expectedResult)
			|| arguments.length != expectedArgs.length
			|| argumentLocals.length != expectedArgs.length)
			throw new InternalError(message);
		for (i in 0...expectedArgs.length)
			if (!IrVerifier.sameType(arguments[i].type, expectedArgs[i]))
				throw new InternalError(message);
	}

	/**
	 * Shared `translate(record, position)` scan loop for map walk records (ADR 0029): counts dropped positions strictly
	 * before `positionLocal` (arg 1) and returns `positionLocal - indexLocal`.
	 */
	public static function emitWalkTranslateLoop(indexLocal:Int, positionLocal:Int,
			loadCount:Array<WasmInstruction>, loadDropAtIndex:Array<WasmInstruction>):Array<WasmInstruction>
		return [Block(null), Loop(null), LocalGet(indexLocal)]
			.concat(loadCount)
			.concat([I32LtS, I32Eqz, BrIf(1)])
			.concat(loadDropAtIndex)
			.concat([
				LocalGet(positionLocal),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(indexLocal),
				I32Const(1),
				I32Add,
				LocalSet(indexLocal),
				Br(0),
				End,
				End,
				LocalGet(positionLocal),
				LocalGet(indexLocal),
				I32Sub,
				Return
			]);

	/** Inheritance depth of each object class in `program`, for base-first or derived-first dispatch ordering. */
	public static function objectInheritanceDepth(program:IrProgram):(String) -> Int {
		var bases:Map<String, Null<String>> = [for (object in program.objects) object.name => object.base];
		function depthOf(name:String):Int {
			var base = bases.get(name);
			return base == null || !bases.exists(base) ? 0 : depthOf(base) + 1;
		}
		return depthOf;
	}
}

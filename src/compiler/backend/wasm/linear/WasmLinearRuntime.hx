package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmClosureIdentity;
import compiler.core.Symbol.SymbolTable;
import compiler.core.InternalError;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.backend.wasm.runtime.WasmFmod;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.ir.IrInstructions;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmLocalRef;
import compiler.backend.wasm.WasmModuleSupport;

class WasmLinearRuntime {
	public static function addImports(context:WasmLinearContext, used:Map<String, Bool>):Void {
		var module = context.module, program = context.program;
		for (native in program.natives)
			if (used.exists(native.name))
				switch native.symbol {
					case "__math_pow", "__math_cos", "__math_sin", "__math_tan", "__math_atan2",
						"__math_exp", "__math_log",
						"sys_time", "__sys_monotonic_time", "sys_cpu_time",
						"sys_thread_cpu_time", "sys_process_memory",
						"sys_getpid", "sys_sleep", "sys_get_char", "sys_exit", "native_alloc", "native_free":
						runtimeImport(module, native);
					case WasmModuleSupport.HOST_STACK_CAPTURE,
						WasmModuleSupport.HOST_STACK_BYTE if (context.options.wasmHostStacks == true):
						runtimeImport(module, native);
					default:
				}
	}

	/** Builds the runtime functions of the natives in `used`, with what they call (WasmLinearContext.runtimeFunction). */
	public static function register(context:WasmLinearContext, used:Map<String, Bool>):Void {
		for (native in context.program.natives)
			if (used.exists(native.name) && !context.functions.exists(native.name)) {
				var index = define(context, native.name);
				if (index != null)
					context.functions.set(native.name, index);
			}
	}

	public static function zeroWasmResult(type:WasmValueType):Array<WasmInstruction>
		return switch type {
			case I32 | Ref(_): [I32Const(0)];
			case I64: [I64Const(0)];
			case F32: [F32Const(0.0)];
			case F64: [F64Const(0.0)];
		};

	static function runtimeImport(module:WasmModule, native:compiler.ir.Ir.IrNative):Int {
		var existing = runtimeImportIndex(module, native);
		if (existing != null)
			return existing;
		var importModule = native.library == null || native.library == "" ? "env" : native.library,
			importName = native.symbol;
		return module.addImport(importModule, importName,
			{
				parameters: [for (argument in native.arguments) WasmModuleSupport.requireValueType(argument)],
				results: resultTypes(native.result)
			});
	}

	static function runtimeImportIndex(module:WasmModule, native:compiler.ir.Ir.IrNative):Null<Int> {
		var importModule = native.library == null || native.library == "" ? "env" : native.library,
			importName = native.symbol;
		for (index in 0...module.imports.length) {
			var imported = module.imports[index];
			if (imported.module == importModule && imported.name == importName)
				return index;
		}
		return null;
	}

	/**
	 * Builds runtime function `name`, a native the program declares or one of the runtime's own helpers, requesting
	 * what it calls from `context`. A declared native is the runtime function of its symbol, whatever it is declared as
	 * (a compiler intrinsic is declared as its symbol, a stdlib extern under its own name). Null when the runtime defines
	 * no function for it, as for natives that lowering expands in place.
	 */
	public static function define(context:WasmLinearContext, name:String):Null<Int> {
		var module = context.module,
			program = context.program,
			allocator = context.allocatorFunction,
			native = context.natives.get(name),
			failure = WasmLinearFailure.of(context);
		if (native != null) {
			var reflection = WasmLinearReflection.define(context, native);
			if (reflection != null)
				return reflection;
			// Semantic closure signatures stay distinct; this native has one fixed I32 ABI, so they share one body.
			if (native.symbol == "__closure_receiver_if_match")
				return context.runtimeFunction(CLOSURE_RECEIVER_QUERY);
		}
		var symbol = native == null ? name : native.symbol;
		var walk = WasmLinearWalkRecords.define(context, name, symbol);
		if (walk != null)
			return walk;
		var typedArray = WasmLinearArrays.define(module, name, symbol, allocator, failure);
		if (typedArray != null)
			return typedArray;
		var dynamicArray = WasmLinearDynamicArrays.define(context, symbol);
		if (dynamicArray != null)
			return dynamicArray;
		var stringRuntime = WasmLinearStrings.define(context, name, symbol);
		if (stringRuntime != null)
			return stringRuntime;
		var bytesRuntime = WasmLinearBytes.define(context, name, symbol);
		if (bytesRuntime != null)
			return bytesRuntime;
		return switch symbol {
			// std.memory.Collector: wasm32's collector only collects fully, and counts its collections in the heap state.
			// Every check calls `std.RuntimeError.raise` itself (ADR 0033): the runtime keeps nothing.
			case "__runtime_error_install":
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: []}, [], [Return]));
			case "__collector_collect" | "__collector_collect_fully":
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [], results: []}, [],
					[Call(context.collectorFunction), Return]));
			case "__collector_collections":
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [], results: [I64]}, [], [
					I32Const(context.heapState),
					I32Load(WasmLayout.HEAP_STATE_COLLECTION_COUNT),
					I64ExtendI32U,
					Return
				]));
			// runtime.IdentityHash: the collector never moves a block, so the address is the object's identity.
			case WasmModuleSupport.IDENTITY_HASH:
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [],
					WasmModuleSupport.mixIdentityHash(0).concat([Return])));
			case CLOSURE_RECEIVER_QUERY: module.addFunction(closureReceiverQuery(name));
			case "__std_int_f64":
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {
					parameters: [F64],
					results: [I32]
				}, [], [
					LocalGet(0),
					I32FromF64,
					Return
				]));
			case "__std_int_dynamic": addDynamicInt(module, name, failure);
			case "__box_sized_i8" | "__box_sized_u8" | "__box_sized_i16" | "__box_sized_u16" | "__box_sized_u32"
				| "__box_sized_u64":
				var width = IrInstructions.sizedBoxWidth(name);
				if (width == null)
					throw new InternalError('Unknown sized box helper: $name');
				addSizedBox(module, width, allocator);
			case "__reflect_is_object": addDynamicIsObject(module, name, program);
			case "__dynamic_object_type_id":
				var body:Array<WasmInstruction> = [
					LocalGet(0),
					I32Eqz,
					If(null),
					I32Const(0),
					Return,
					End,
					LocalGet(0),
					I32Const(1),
					I32And,
					If(null),
					I32Const(0),
					Return,
					End
				];
				// A class's type id is its class id after CLASS_BASE: its hash is in the classes' table.
				var plan = module.runtimeTypeIds, classHashes = plan == null ? 0 : plan.classHashes.length;
				if (classHashes > 0)
					body = body.concat([
						LocalGet(0),
						I32Load(0),
						I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
						I32Sub,
						I32Const(classHashes),
						I32LtU,
						If(null),
						LocalGet(0),
						I32Load(0),
						I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
						I32Sub,
						I32Const(2),
						I32Shl,
						I32Load(module.classHashTable),
						Return,
						End
					]);
				if (plan != null)
					for (pair in plan.remapped())
						body = body.concat([
							LocalGet(0),
							I32Load(0),
							I32Const(pair.id),
							I32Eq,
							If(null),
							I32Const(pair.hash),
							Return,
							End
						]);
				body = body.concat([LocalGet(0), I32Load(0), Return]);
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {
					parameters: [I32],
					results: [I32]
				}, [], body));
			// One body per test: an exception's match is the subtype test.
			case "__std_is_of_type" | "__exception_matches":
				if (name == "__std_is_of_type") addTypeTest(module, name, program, false);
				else context.runtimeFunction("__std_is_of_type");
			case "__std_is_exact_type":
				if (name == symbol) addTypeTest(module, name, program, true);
				else context.runtimeFunction(symbol);
			case "__dynamic_equal": addDynamicEqual(module, name, context.runtimeFunction("__string_equal"), program,
				context.functions.get(WasmClosureIdentity.FUNCTION));
			// Natives std and generated bindings declare: only reached for a declared native, which `native` is.
			case "__reflect_is_enum":
				if (native == null || native.arguments.length != 1
					|| !compiler.ir.IrVerifier.sameType(native.arguments[0], Dyn)
					|| !compiler.ir.IrVerifier.sameType(native.result, Bool))
					throw new InternalError("Invalid Wasm32 enum kind query signature");
				var ids = [for (declaration in program.enums)
					module.runtimeTypeId(Enum(SymbolTable.intern(declaration.name)))];
				ids.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
				var body:Array<WasmInstruction> = ids.length == 0 ? [] : [
					LocalGet(0),
					I32Eqz,
					LocalGet(0),
					I32Const(1),
					I32And,
					I32Or,
					If(null),
					I32Const(0),
					Return,
					End,
					LocalGet(0),
					I32Load(0),
					LocalSet(1)
				];
				appendEnumKindCheck(body, ids, 0, ids.length);
				body.push(Return);
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]},
					ids.length == 0 ? [] : [{type: I32}], body));
			case "__reflect_is_function": module.addFunction(WasmFunctionBuilder.fromRaw(name, {
				parameters: [I32],
				results: [I32]
			}, [], [
				LocalGet(0),
				I32Eqz,
				If(null),
				I32Const(0),
				Return,
				End,
				LocalGet(0),
				I32Const(1),
				I32And,
				If(null),
				I32Const(1),
				Return,
				End,
				LocalGet(0),
				I32Load(0),
				I32Const(WasmLayout.CLOSURE_TYPE_ID),
				I32Eq,
				Return
			]));
			case "__haxeon_varargs_call": module.addFunction(WasmFunctionBuilder.fromRaw(name, {
				parameters: [I32, I32],
				results: [I32]
			}, [], [
				LocalGet(0),
				I32Load(WasmLayout.CLOSURE_RECEIVER_OFFSET),
				LocalGet(1),
				LocalGet(0),
				I32Load(WasmLayout.CLOSURE_FUNCTION_OFFSET),
				CallIndirect(module.typeIndex({
					parameters: [I32, I32],
					results: [I32]
				})),
				Return
			]));
			case "fun_compare": addCompareMethods(module, name);
			case "__math_pow", "__math_cos", "__math_sin", "__math_tan", "__math_atan2",
				"__math_exp", "__math_log":
				native == null ? null : runtimeImportIndex(module, native);
			case "__math_floor", "__math_ceil", "__math_round": addMathRoundToInt(module, name, symbol);
			case "__math_is_finite": addMathIsFinite(module, name);
			case "__math_is_nan": addMathIsNaN(module, name);
			case "__math_sqrt": addMathSqrt(module, name);
			case "__math_abs": module.addFunction(WasmFunctionBuilder.fromRaw(name, {
				parameters: [F64],
				results: [F64]
			}, [],
				[
					LocalGet(0),
					F64Abs,
					Return
				]));
			case "__math_min", "__math_max":
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [F64, F64], results: [F64]},
					[], [
						LocalGet(0),
						LocalGet(1),
						symbol == "__math_min" ? F64Min : F64Max,
						Return
					]));
			case "__math_fmod": module.addFunction(WasmFunctionBuilder.fromRaw(name, {
				parameters: [F64, F64],
				results: [F64]
			}, WasmFmod.locals(),
				WasmFmod.body()));
			case "sys_time", "__sys_monotonic_time", "sys_cpu_time", "sys_thread_cpu_time", "sys_process_memory",
				"sys_getpid", "sys_sleep",
				"sys_get_char", "sys_exit",
				"native_alloc", "native_free":
				native == null ? null : runtimeImportIndex(module, native);
			// Without CompileOptions.wasmHostStacks a stack has no bytes, and the module imports nothing for it.
			case WasmModuleSupport.HOST_STACK_CAPTURE, WasmModuleSupport.HOST_STACK_BYTE:
				if (native == null)
					null;
				else if (context.options.wasmHostStacks == true)
					runtimeImportIndex(module, native);
				else
					module.addFunction(WasmFunctionBuilder.fromRaw(name, {
						parameters: [for (_ in native.arguments) I32],
						results: [I32]
					}, [], [
						I32Const(0),
						Return
					]));
			default: null;
		};
	}

	/** The one body every `__closure_receiver_if_match` native shares. */
	static inline final CLOSURE_RECEIVER_QUERY = "$closure-receiver-if-match";


	/** Bound methods compare by function and receiver, matching HashLink and Wasm GC. */
	/** The receiver of a bound-method closure whose function is the static closure's, or 0. */
	static function closureReceiverQuery(name:String):WasmFunction
		return WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, I32],
			results: [I32]
		}, [], [
			LocalGet(0),
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Const(1),
			I32And,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Load(0),
			I32Const(WasmLayout.CLOSURE_TYPE_ID),
			I32Eq,
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Load(WasmLayout.CLOSURE_FUNCTION_OFFSET),
			LocalGet(1),
			I32Const(-2),
			I32And,
			I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET),
			I32Eq,
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Load(WasmLayout.CLOSURE_RECEIVER_OFFSET),
			Return
		]);

	static function addCompareMethods(module:WasmModule, name:String):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]}, [], [
			LocalGet(0),
			LocalGet(1),
			I32Eq,
			If(null),
			I32Const(1),
			Return,
			End,
			LocalGet(0),
			I32Eqz,
			LocalGet(1),
			I32Eqz,
			I32Or,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Const(1),
			I32And,
			LocalGet(1),
			I32Const(1),
			I32And,
			I32Or,
			If(null),
			LocalGet(0),
			I32Const(1),
			I32And,
			LocalGet(1),
			I32Const(1),
			I32And,
			I32And,
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Const(-2),
			I32And,
			I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET),
			LocalGet(1),
			I32Const(-2),
			I32And,
			I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET),
			I32Eq,
			Return,
			End,
			LocalGet(0),
			I32Load(0),
			I32Const(WasmLayout.CLOSURE_TYPE_ID),
			I32Eq,
			LocalGet(1),
			I32Load(0),
			I32Const(WasmLayout.CLOSURE_TYPE_ID),
			I32Eq,
			I32And,
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			I32Load(WasmLayout.CLOSURE_FUNCTION_OFFSET),
			LocalGet(1),
			I32Load(WasmLayout.CLOSURE_FUNCTION_OFFSET),
			I32Eq,
			LocalGet(0),
			I32Load(WasmLayout.CLOSURE_RECEIVER_OFFSET),
			LocalGet(1),
			I32Load(WasmLayout.CLOSURE_RECEIVER_OFFSET),
			I32Eq,
			I32And,
			Return
		]));
	}

	/** Emit a balanced membership test over the header ID already loaded into local 1. */
	static function appendEnumKindCheck(body:Array<WasmInstruction>, ids:Array<Int>, first:Int, last:Int):Void {
		if (first == last) {
			body.push(I32Const(0));
		} else if (last - first == 1) {
			body.push(LocalGet(1));
			body.push(I32Const(ids[first]));
			body.push(I32Eq);
		} else {
			var middle = first + ((last - first) >> 1);
			body.push(LocalGet(1));
			body.push(I32Const(ids[middle]));
			body.push(I32LtS);
			body.push(If(I32));
			appendEnumKindCheck(body, ids, first, middle);
			body.push(Else);
			appendEnumKindCheck(body, ids, middle, last);
			body.push(End);
		}
	}


	public static function append(body:Array<WasmInstruction>, instructions:Array<WasmInstruction>):Void
		for (instruction in instructions)
			body.push(instruction);

	/** `Std.int` of a Dynamic: a number by the box reader (`WasmNumberBoxes`), a Bool as its Int, null as zero. */
	static function addDynamicInt(module:WasmModule, name:String, failure:WasmLinearFailure):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			value = builder.parameter("value", 0),
			kind = builder.local("kind", I32),
			integer = builder.local("integer", I64),
			number = builder.local("number", F64);
		builder.localGet(value);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.return_();
		});
		for (instruction in readNumberBox(module, value, kind, integer, number))
			builder.emit(instruction);
		builder.localGet(kind);
		builder.i32Const(WasmNumberBoxes.FLOAT);
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(number);
			builder.emit(I32FromF64);
			builder.return_();
		});
		builder.localGet(kind);
		builder.if_(builder -> {
			builder.localGet(integer);
			builder.emit(I32WrapI64);
			builder.return_();
		});
		builder.localGet(value);
		builder.emit(I32Load(0));
		builder.i32Const(module.runtimeTypeId(Bool));
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(value);
			builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
			builder.return_();
		});
		failure.emit(builder, InvalidCast);
		return module.addFunction(builder.finish());
	}

	/**
	 * A sized integer held in its compute type, as a Dynamic (`IrInstructions.toDynSized`): a box of its width, in its
	 * family's layout (WasmNumberBoxes), a UInt32's value zero-extended.
	 */
	static function addSizedBox(module:WasmModule, width:IrType, allocator:Int):Int {
		var family = WasmNumberBoxes.family(width), wide = family.match(I64);
		var builder = new WasmFunctionBuilder(IrInstructions.sizedBoxName(width),
			{parameters: [width.match(U64) ? I64 : I32], results: [I32]}),
			value = builder.parameter("value", 0),
			box = builder.local("box", I32);
		builder.i32Const(wide ? WasmLayout.DYN_I64_SIZE : WasmLayout.DYN_I32_SIZE);
		builder.call(builder.functionRef(allocator));
		builder.localSet(box);
		builder.localGet(box);
		builder.i32Const(module.runtimeTypeId(width));
		builder.emit(I32Store(0));
		builder.localGet(box);
		builder.localGet(value);
		if (width.match(U32))
			builder.emit(I64ExtendI32U);
		builder.emit(wide ? I64Store(WasmLayout.DYN_PAYLOAD_OFFSET) : I32Store(WasmLayout.DYN_PAYLOAD_OFFSET));
		builder.localGet(box);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/**
	 * Reads the number the box at `value` holds into the locals `kind`, `integer` (an i64) and `number` (an f64), as
	 * `WasmNumberBoxes` describes: each width by its family's layout, and a UInt64 past the Int64 range as unsigned.
	 */
	public static function readNumberBox(module:WasmModule, value:Int, kind:Int, integer:Int,
			number:Int):Array<WasmInstruction> {
		function family(core:IrType):Array<WasmInstruction> {
			var test:Array<WasmInstruction> = [];
			for (member in WasmNumberBoxes.members(core)) {
				test = test.concat([LocalGet(value), I32Load(0), I32Const(module.runtimeTypeId(member)), I32Eq]);
				if (test.length > 4)
					test.push(I32Or);
			}
			return test.concat([If(null)]);
		}
		function found(found:Int):Array<WasmInstruction>
			return [I32Const(found), LocalSet(kind)];
		return [I32Const(WasmNumberBoxes.NONE), LocalSet(kind), LocalGet(value), If(null)].concat(family(I32))
			.concat([LocalGet(value), I32Load(WasmLayout.DYN_PAYLOAD_OFFSET), I64ExtendI32S, LocalSet(integer)])
			.concat(found(WasmNumberBoxes.INTEGER))
			.concat([Else])
			.concat(family(I64))
			.concat([LocalGet(value), I64Load(WasmLayout.DYN_PAYLOAD_OFFSET), LocalSet(integer)])
			.concat(found(WasmNumberBoxes.INTEGER))
			.concat([
				LocalGet(value), I32Load(0), I32Const(module.runtimeTypeId(U64)), I32Eq, LocalGet(integer), I64Const(0),
				I64LtS,
				I32And, If(null)
			])
			.concat(found(WasmNumberBoxes.UNSIGNED))
			.concat([End, Else])
			.concat(family(F64))
			.concat([LocalGet(value), F64Load(WasmLayout.DYN_PAYLOAD_OFFSET), LocalSet(number)])
			.concat(found(WasmNumberBoxes.FLOAT))
			.concat([End, End, End, End]);
	}

	/** Pushes whether the box type id that `pushId` pushes is one of `ids`. */
	static function idIn(builder:WasmFunctionBuilder, pushId:WasmFunctionBuilder->Void, ids:Array<Int>):Void {
		for (index in 0...ids.length) {
			pushId(builder);
			builder.i32Const(ids[index]);
			builder.emit(I32Eq);
			if (index > 0)
				builder.emit(I32Or);
		}
	}

	/** The type ids of the boxes in the family of the core box `core` (WasmNumberBoxes). */
	static function familyIds(module:WasmModule, core:IrType):Array<Int>
		return [for (member in WasmNumberBoxes.members(core)) module.runtimeTypeId(member)];

	static function addDynamicIsObject(module:WasmModule, name:String, program:IrProgram):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			value = builder.parameter("value", 0);
		for (object in program.objects) {
			builder.localGet(value);
			builder.i32Const(module.runtimeTypeId(Obj(SymbolTable.intern(object.name))));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.i32Const(1);
				builder.return_();
			});
		}
		for (enumDecl in program.enums) {
			builder.localGet(value);
			builder.i32Const(module.runtimeTypeId(Enum(SymbolTable.intern(enumDecl.name))));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.i32Const(1);
				builder.return_();
			});
		}
		builder.localGet(value);
		builder.i32Const(1);
		builder.emit(I32And);
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.return_();
		});
		builder.localGet(value);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.return_();
		});
		for (typeId in [
			WasmLayout.CLOSURE_TYPE_ID,
			module.runtimeTypeId(Bool),
			module.runtimeTypeId(RawPtr),
			module.runtimeTypeId(TypeRef),
			module.runtimeTypeId(Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK)),
			module.runtimeTypeId(Bytes),
			module.runtimeTypeId(ManagedBytes)
		].concat(familyIds(module, I32)).concat(familyIds(module, I64)).concat(familyIds(module, F64))) {
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.i32Const(typeId);
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.i32Const(0);
				builder.return_();
			});
		}
		builder.i32Const(1);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/**
	 * Whether `value` is of the type `typeId` names, exactly or as a subtype. With the classes' subtree ends placed
	 * (`WasmModule.classSubtreeEnds`), an object with a class id answers its subtype test from its id: under a class with an id when the
	 * table puts it in that class's subtree, under an interface or a class without an id when its id lies in the type's ranges
	 * (`WasmModuleSupport.classIdTests`); only values with no class id walk the types one by one.
	 */
	public static function addTypeTest(module:WasmModule, name:String, program:IrProgram, exact:Bool):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			value = builder.parameter("value", 0),
			typeId = builder.parameter("typeId", 1),
			result = builder.local("result", I32);
		builder.localGet(value);
		builder.i32Eqz();
		builder.ifElse(builder -> {
			builder.i32Const(0);
			builder.localSet(result);
		}, builder -> {
			// Static closures are tagged table slots, not heap headers.
			builder.localGet(value);
			builder.i32Const(1);
			builder.emit(I32And);
			builder.if_(builder -> {
				builder.i32Const(0);
				builder.return_();
			});
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.localGet(typeId);
			builder.emit(I32Eq);
			builder.localSet(result);
			var classIds = !exact && module.classSubtreeEnds >= 0 ? program.classIds : null;
			if (classIds != null)
				classTypeTest(builder, module, program, value, typeId, result);
			var iteratorTypes:Map<String, Bool> = [];
			for (fn in program.functions) {
				var ir = fn.encodedBody();
				for (row in ir.rows())
					if (ir.opcode(row) == IrOpcode.TypeValue) {
						var type = ir.typeOperand(row);
						switch type {
							case Iterator(_) if (!iteratorTypes.exists(IrTypeIdentity.text(type))):
								iteratorTypes.set(IrTypeIdentity.text(type), true);
								builder.localGet(typeId);
								builder.i32Const(module.runtimeTypeId(type));
								builder.emit(I32Eq);
								builder.if_(builder -> {
									builder.localGet(value);
									builder.emit(I32Load(0));
									builder.i32Const(module.runtimeTypeId(Abstract(compiler.ir.IrTypeTools
										.HX_ITERATOR)));
									builder.emit(I32Eq);
									builder.localGet(value);
									builder.emit(I32Load(WasmLayout.ITERATOR_TYPE_OFFSET));
									builder.localGet(typeId);
									builder.emit(I32Eq);
									builder.emit(I32And);
									builder.localSet(result);
								});
							default:
						}
					}
			}
			// A number box is each number type its own type widens to without loss (ADR 0024 decision 5): an Int a Float and
			// an Int64, a boxed Int16 an Int16, an Int and a Float.
			if (!exact)
				for (target in WasmNumberBoxes.TYPES) {
					var sources = [
						for (source in WasmNumberBoxes.TYPES)
							if (!IrTypeIdentity.same(source, target) && IrTypeTools.widens(source, target))
							module.runtimeTypeId(source)
					];
					if (sources.length == 0)
						continue;
					builder.localGet(typeId);
					builder.i32Const(module.runtimeTypeId(target));
					builder.emit(I32Eq);
					idIn(builder, builder -> {
						builder.localGet(value);
						builder.emit(I32Load(0));
					}, sources);
					builder.emit(I32And);
					builder.if_(builder -> {
						builder.i32Const(1);
						builder.localSet(result);
					});
				}
			if (!exact)
				for (object in program.objects) {
					// An object with a class id was answered above.
					if (classIds != null && classIds.ids.exists(object.name))
						continue;
					var accepted = [module.runtimeTypeId(Obj(SymbolTable.intern(object.name)))];
					var interfaceNames:Array<String> = object.interfaces.copy();
					var base = object.base;
					while (base != null) {
						accepted.push(module.runtimeTypeId(Obj(SymbolTable.intern(base))));
						var next:Null<String> = null;
						for (candidate in program.objects)
							if (candidate.name == base) {
								next = candidate.base;
								// A subclass implements whatever its superclasses do.
								for (interfaceName in candidate.interfaces)
									interfaceNames.push(interfaceName);
							}
						base = next;
					}
					// An interface also stands for every interface it extends.
					var visited:Map<String, Bool> = [];
					while (interfaceNames.length > 0) {
						var interfaceName = interfaceNames.pop();
						if (interfaceName == null || visited.exists(interfaceName))
							continue;
						visited.set(interfaceName, true);
						accepted.push(module.runtimeTypeId(Virtual(SymbolTable.intern(interfaceName))));
						for (declaration in program.interfaces)
							if (declaration.name == interfaceName)
								for (parent in declaration.bases)
									interfaceNames.push(parent);
					}
					// Exact match `load(value, 0) == typeId` was already computed above; only types with
					// supertypes or interfaces need an extra check.
					if (accepted.length <= 1)
						continue;
					builder.localGet(value);
					builder.emit(I32Load(0));
					builder.i32Const(module.runtimeTypeId(Obj(SymbolTable.intern(object.name))));
					builder.emit(I32Eq);
					builder.if_(builder -> {
						for (index in 0...accepted.length) {
							builder.localGet(typeId);
							builder.i32Const(accepted[index]);
							builder.emit(I32Eq);
							if (index > 0)
								builder.emit(I32Or);
						}
						builder.localSet(result);
					});
				}
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/**
	 * The subtype test of an object with a class id, which returns; a value with none goes on. The value's class is under a class with an
	 * id when `t <= c < end[t]` in the subtree table; an interface or a class without an id covers its ranges.
	 */
	static function classTypeTest(builder:WasmFunctionBuilder, module:WasmModule, program:IrProgram, value:Int,
			typeId:Int,
			result:Int):Void {
		var plan = module.runtimeTypeIds;
		if (plan == null)
			throw new compiler.core.InternalError("A class subtree table needs the module's type ids");
		var count = plan.classHashes.length,
			base = compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE,
			classId = builder.local("classId", I32),
			tested = builder.local("tested", I32);
		builder.emitAll([
			LocalGet(value),
			I32Load(0),
			I32Const(base),
			I32Sub,
			LocalTee(classId),
			I32Const(count),
			I32LtU
		]);
		builder.if_(builder -> {
			// Its own class, which the exact comparison found.
			builder.localGet(result);
			builder.if_(builder -> {
				builder.i32Const(1);
				builder.return_();
			});
			builder.emitAll([LocalGet(typeId), I32Const(base), I32Sub, LocalTee(tested), I32Const(count), I32LtU]);
			builder.if_(builder -> {
				builder.emitAll([
					LocalGet(classId), LocalGet(tested), I32Sub, LocalGet(tested), I32Const(4), I32Mul,
					I32Load(module.classSubtreeEnds), LocalGet(tested), I32Sub, I32LtU
				]);
				builder.return_();
			});
			for (test in compiler.backend.wasm.WasmModuleSupport.classIdTests(program, module)) {
				builder.emitAll([LocalGet(typeId), I32Const(test.typeId), I32Eq]);
				builder.if_(builder -> {
					builder.emitAll(compiler.backend.wasm.WasmModuleSupport.classIdIn(classId, test.ranges));
					builder.return_();
				});
			}
			builder.i32Const(0);
			builder.return_();
		});
	}


	/** `Math.sqrt` is the f64.sqrt instruction, not a call out to the host. */
	static function addMathSqrt(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [F64], results: [F64]}, [], [
			LocalGet(0),
			F64Sqrt,
			Return
		]));

	/**
		`Math.floor`, `Math.ceil` and `Math.round` round in f64 and truncate to Int, as HashLink's `(int)floor(x)` and
		`(int)floor(x + 0.5)` and the Wasm GC backend do; the truncation is `Std.int`'s.
	**/
	static function addMathRoundToInt(module:WasmModule, name:String, symbol:String):Int {
		var rounding:Array<WasmInstruction> = switch symbol {
			case "__math_floor": [F64Floor];
			case "__math_ceil": [F64Ceil];
			case "__math_round": [F64Const(0.5), F64Add, F64Floor];
			default: throw new InternalError('Unknown rounding native $symbol');
		};
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [F64], results: [I32]}, [],
			[LocalGet(0)].concat(rounding).concat([
				I32FromF64,
				Return
			])));
	}

	static function addMathIsFinite(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [F64], results: [I32]}, [],
			[
				LocalGet(0),
				F64Abs,
				F64Const(1.7976931348623157e308),
				F64Le,
				Return
			]));

	static function addMathIsNaN(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [F64], results: [I32]}, [],
			[
				LocalGet(0),
				LocalGet(0),
				F64Eq,
				I32Eqz,
				Return
			]));

	/** Replaces both arguments by their identities (`WasmClosureIdentity`), so a closure equals its casts. */
	static function unwrapClosures(identity:Null<Int>):Array<WasmInstruction>
		return identity == null ? [] : [
			LocalGet(0),
			Call(identity),
			LocalSet(0),
			LocalGet(1),
			Call(identity),
			LocalSet(1)
		];

	public static function addDynamicEqual(module:WasmModule, name:String, stringEqual:Int, program:IrProgram,
			identity:Null<Int>):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			left = builder.parameter("left", 0),
			right = builder.parameter("right", 1),
			result = builder.local("result", I32),
			leftType = builder.local("leftType", I32),
			rightType = builder.local("rightType", I32),
			leftKind = builder.local("leftKind", I32),
			leftInteger = builder.local("leftInteger", I64),
			leftNumber = builder.local("leftNumber", F64),
			rightKind = builder.local("rightKind", I32),
			rightInteger = builder.local("rightInteger", I64),
			rightNumber = builder.local("rightNumber", F64);
		builder.emitAll(unwrapClosures(identity));
		// Static closures are tagged addresses of immutable descriptors, not heap objects.
		builder.localGet(left);
		builder.i32Const(1);
		builder.emit(I32And);
		builder.localGet(right);
		builder.i32Const(1);
		builder.emit(I32And);
		builder.emit(I32Or);
		builder.if_(builder -> {
			builder.localGet(left);
			builder.i32Const(1);
			builder.emit(I32And);
			builder.localGet(right);
			builder.i32Const(1);
			builder.emit(I32And);
			builder.emit(I32And);
			builder.i32Eqz();
			builder.if_(builder -> {
				builder.i32Const(0);
				builder.return_();
			});
			builder.localGet(left);
			builder.i32Const(-2);
			builder.emit(I32And);
			builder.emit(I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET));
			builder.localGet(right);
			builder.i32Const(-2);
			builder.emit(I32And);
			builder.emit(I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET));
			builder.emit(I32Eq);
			builder.return_();
		});
		builder.i32Const(0);
		builder.localSet(result);
		builder.localGet(left);
		builder.localGet(right);
		builder.emit(I32Eq);
		builder.ifElse(builder -> {
			builder.localGet(left);
			builder.i32Eqz();
			builder.ifElse(builder -> {
				builder.i32Const(1);
				builder.localSet(result);
			}, builder -> {
				// A box is itself, unless it holds NaN.
				for (instruction in readNumberBox(module, left, leftKind, leftInteger, leftNumber))
					builder.emit(instruction);
				builder.localGet(leftKind);
				builder.i32Const(WasmNumberBoxes.FLOAT);
				builder.emit(I32Eq);
				builder.ifElse(builder -> {
					builder.localGet(leftNumber);
					builder.localGet(leftNumber);
					builder.emit(F64Eq);
					builder.localSet(result);
				}, builder -> {
					builder.i32Const(1);
					builder.localSet(result);
				});
			});
		}, builder -> {
			builder.localGet(left);
			builder.i32Eqz();
			builder.ifElse(_ -> {}, builder -> {
				builder.localGet(right);
				builder.i32Eqz();
				builder.ifElse(_ -> {}, builder -> {
					// Numbers are equal by value, whatever their boxes (WasmNumberBoxes).
					for (instruction in readNumberBox(module, left, leftKind, leftInteger, leftNumber)
						.concat(readNumberBox(module, right, rightKind, rightInteger, rightNumber)))
						builder.emit(instruction);
					// Both are numbers: neither kind is NONE, which is zero.
					builder.localGet(leftKind);
					builder.i32Eqz();
					builder.localGet(rightKind);
					builder.i32Eqz();
					builder.emit(I32Or);
					builder.i32Eqz();
					builder.if_(builder -> {
						for (instruction in WasmNumberBoxes.equal(leftKind, leftInteger, leftNumber, rightKind,
							rightInteger,
							rightNumber))
							builder.emit(instruction);
						builder.return_();
					});
					builder.localGet(left);
					builder.emit(I32Load(0));
					builder.localSet(leftType);
					builder.localGet(right);
					builder.emit(I32Load(0));
					builder.localSet(rightType);
					builder.localGet(leftType);
					builder.localGet(rightType);
					builder.emit(I32Eq);
					builder.if_(builder -> {
						builder.localGet(leftType);
						builder.i32Const(module.runtimeTypeId(Bytes));
						builder.emit(I32Eq);
						builder.ifElse(builder -> {
							builder.localGet(left);
							builder.localGet(right);
							builder.call(builder.functionRef(stringEqual));
							builder.localSet(result);
						}, builder -> {
							// The other boxes with an i32 payload are equal when it is.
							idIn(builder, builder -> builder.localGet(leftType), [
								for (type in ([RawPtr, TypeRef, Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK),
									Bool]:Array<IrType>))
									module.runtimeTypeId(type)
							]);
							builder.ifElse(builder -> {
								builder.localGet(left);
								builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
								builder.localGet(right);
								builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
								builder.emit(I32Eq);
								builder.localSet(result);
							}, builder -> appendNullaryEnumEqual(module, builder, program, left, right, leftType,
								result));
						});
					});
				});
			});
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** Two values of the same enum are equal when they are the same constructor and it takes no arguments. */
	static function appendNullaryEnumEqual(module:WasmModule, builder:WasmFunctionBuilder, program:IrProgram,
			left:WasmLocalRef, right:WasmLocalRef,
			leftType:WasmLocalRef, result:WasmLocalRef):Void {
		for (enumDecl in program.enums) {
			var nullary = [
				for (index in 0...enumDecl.cases.length)
					if (enumDecl.cases[index].params.length == 0) index
			];
			if (nullary.length == 0)
				continue;
			builder.localGet(leftType);
			builder.i32Const(module.runtimeTypeId(Enum(SymbolTable.intern(enumDecl.name))));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.localGet(left);
				builder.emit(I32Load(WasmLayout.HEADER_SIZE));
				builder.localGet(right);
				builder.emit(I32Load(WasmLayout.HEADER_SIZE));
				builder.emit(I32Eq);
				builder.if_(builder -> {
					for (position in 0...nullary.length) {
						builder.localGet(left);
						builder.emit(I32Load(WasmLayout.HEADER_SIZE));
						builder.i32Const(nullary[position]);
						builder.emit(I32Eq);
						if (position > 0)
							builder.emit(I32Or);
					}
					builder.localSet(result);
				});
			});
		}
	}

	/** The payload of a number box of `type` (I32, I64 or F64) on the stack's box address, as an i64 or as an f64. */
	static function numberPayload(type:IrType, asInteger:Bool):Array<WasmInstruction>
		return switch type {
			case I32: [I32Load(WasmLayout.DYN_PAYLOAD_OFFSET), asInteger ? I64ExtendI32S : F64ConvertI32S];
			case I64: asInteger ? [I64Load(WasmLayout.DYN_PAYLOAD_OFFSET)] : [
				I64Load(WasmLayout.DYN_PAYLOAD_OFFSET),
				F64ConvertI64S
			];
			default: [F64Load(WasmLayout.DYN_PAYLOAD_OFFSET)];
		};


	static function resultTypes(type:IrType):Array<WasmValueType>
		return (switch (type) {
			case Void: true;
			default: false;
		}) ? [] : [WasmModuleSupport.requireValueType(type)];
}

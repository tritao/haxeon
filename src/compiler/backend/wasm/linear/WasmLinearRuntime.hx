package compiler.backend.wasm.linear;

import compiler.core.InternalError;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.analysis.IrReachability;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrType;
import compiler.backend.wasm.WasmFmod;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmNumberBoxes;
import compiler.ir.model.IrInstructionBuilder.IrInstructions;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.WasmFunctionBuilder.WasmLocalRef;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.EnumStringDescriptors;
import compiler.core.StdlibNames;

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

	static function runtimeImport(module:WasmModule, native:compiler.ir.model.Ir.IrNative):Int {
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

	static function runtimeImportIndex(module:WasmModule, native:compiler.ir.model.Ir.IrNative):Null<Int> {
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
			strings = context.strings,
			native = context.natives.get(name),
			failure = WasmLinearFailure.of(context);
		function bytesDataPointer():Int
			return context.runtimeFunction("__haxeon_bytes_data_pointer");
		if (native != null) {
			var reflection = WasmLinearReflection.define(context, native);
			if (reflection != null)
				return reflection;
			// Semantic closure signatures stay distinct; this native has one fixed I32 ABI, so they share one body.
			if (native.symbol == "__closure_receiver_if_match")
				return context.runtimeFunction(CLOSURE_RECEIVER_QUERY);
		}
		var symbol = native == null ? name : native.symbol;
		var mapParts = WasmModuleSupport.mapNativeParts(symbol);
		if (mapParts != null)
			return addMapRuntimeFunction(context, name, mapParts.mapName, mapParts.operation);
		if (StringTools.startsWith(symbol, MAP_FIND_PREFIX)) {
			var mapName = symbol.substr(MAP_FIND_PREFIX.length), keyType = mapKeyType(mapName);
			return addMapFind(module, name, keyType, mapValueType(mapName), mapStringEqual(context, keyType));
		}
		var typedArray = WasmLinearArrays.define(module, name, symbol, allocator,
			() -> context.runtimeFunction("__string_equal"));
		if (typedArray != null)
			return typedArray;
		var dynamicArray = WasmLinearDynamicArrays.define(context, symbol);
		if (dynamicArray != null)
			return dynamicArray;
		return switch symbol {
			// std.memory.Collector: wasm32's collector only collects fully, and counts its collections in the heap state.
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
			case CLOSURE_RECEIVER_QUERY: module.addFunction(closureReceiverQuery(name));
			case "__haxeon_bytes_data_pointer": addBytesDataPointer(module);
			case "__haxeon_cstring_copy": addCStringCopy(module, allocator);
			case "__haxeon_i32_to_string": addIntToString(module, name, allocator);
			case "__haxeon_i64_to_string": addInt64ToString(module, name, allocator);
			case UNSIGNED_64_TO_STRING: addUnsigned64ToString(module, allocator);
			case "__string_length":
				var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]});
				var result = builder.local("length", I32);
				builder.emitAll(compiler.backend.wasm.WasmUtf16Strings.length(utf8String(0),
					() -> builder.local("utf16-" + builder.locals.length, I32), result));
				builder.localGet(result);
				builder.return_();
				module.addFunction(builder.finish());
			case "__string_char_code_at": addStringCharCodeAt(module, name);
			case "__string_concat": addStringConcat(module, name, allocator, requiredStringOffset(strings, "null"));
			case "__string_to_lower_case": addStringCase(module, name, allocator, true);
			case "__string_to_upper_case": addStringCase(module, name, allocator, false);
			case "__string_index_of":
				addStringSearchWithoutStart(module, name, context.runtimeFunction("__string_index_of_from"), false);
			case "__string_index_of_from": addStringSearch(module, name, false);
			case "__string_last_index_of":
				addStringSearchWithoutStart(module, name, context.runtimeFunction("__string_last_index_of_from"), true);
			case "__string_last_index_of_from": addStringSearch(module, name, true);
			case "__string_substring": addStringSubstring(module, name, allocator);
			case "__string_char_at": addStringCharAt(module, name, context.runtimeFunction("__string_substring"));
			case "__string_from_char_code": addStringFromCharCode(module, name, allocator);
			case "__string_equal": addStringEqual(module, name);
			case "__string_compare_full": addStringCompareFull(module, name);
			case "__string_split":
				addStringSplit(module, name, allocator, context.runtimeFunction(STRING_SPLIT_SUBSTRING));
			case STRING_SPLIT_SUBSTRING: addStringByteSubstring(module, name, allocator);
			case "__std_int_f64":
				module.addFunction(WasmFunctionBuilder.fromRaw(name, {
					parameters: [F64],
					results: [I32]
				}, [], [
					LocalGet(0),
					I32FromF64,
					Return
				]));
			case "__std_int_dynamic": addDynamicInt(module, name);
			case "__box_sized_i8" | "__box_sized_u8" | "__box_sized_i16" | "__box_sized_u16" | "__box_sized_u32"
				| "__box_sized_u64":
				addSizedBox(module, IrInstructions.sizedBoxWidth(name), allocator);
			case "__reflect_is_object": addDynamicIsObject(module, name, program);
			case "__std_string":
				if (context.enumStringDescriptors != null && context.enumStringDescriptors.hasPayload
					|| programMapNames(program).length > 0)
					context.runtimeFunction("__string_concat");
				var index = module.addFunction(dynamicString(module, name, strings, program,
					context.runtimeFunction("__haxeon_i32_to_string"),
					context.runtimeFunction("__haxeon_i64_to_string"), context.runtimeFunction(UNSIGNED_64_TO_STRING)));
				context.functions.set(name, index);
				// Requested once the functions it calls have indices: complete it now (finalizeDynamicString).
				if (context.functionsDeclared)
					finalizeDynamicString(context);
				index;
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
				for (pair in module.runtimeTypeIds.remapped())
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
			case "__std_is_of_type", "__std_is_exact_type", "__exception_matches": addTypeTest(module, name, program);
			case "__dynamic_equal": addDynamicEqual(module, name, context.runtimeFunction("__string_equal"), program);
			case "__array_join_bytes":
				WasmLinearArrays.addArrayJoinBytes(module, name, allocator, context.runtimeFunction("__string_concat"));
			// Natives std and generated bindings declare: only reached for a declared native, which `native` is.
			case "__reflect_is_enum":
				if (native == null || native.arguments.length != 1
					|| !compiler.ir.verify.IrVerifier.sameType(native.arguments[0], Dyn)
					|| !compiler.ir.verify.IrVerifier.sameType(native.result, Bool))
					throw new InternalError("Invalid Wasm32 enum kind query signature");
				var ids = [for (declaration in program.enums) module.runtimeTypeId(Enum(declaration.name))];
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
			case "__bytes_alloc": addBytesAlloc(module, name, allocator);
			case "__int64_to_string": addInt64ToString(module, name, allocator);
			case "__int64_parse": addInt64Parse(module, name, failure);
			case "__string_starts_with": addStringAffix(module, name, false, failure);
			case "__string_ends_with": addStringAffix(module, name, true, failure);
			case "__runtime_ascii_string": addAsciiString(module, name, allocator);
			case "__runtime_set_ascii": addSetAscii(module, name);
			case "__bytes_of_string": addBytesFromString(module, name, allocator);
			case "__bytes_view": addBytesView(module, name, allocator);
			case "__bytes_sub", "structSlice": addBytesSlice(module, name, allocator, bytesDataPointer(), false);
			case "__bytes_length": addBytesLength(module, name);
			// Strings are laid out as bytes are, and are UTF-8 already.
			case "__string_utf8_length": addBytesLength(module, name);
			case "__string_byte_at": addStringByteAt(module, name);
			case "__string_byte_slice": addStringByteSlice(module, name, allocator);
			case "__bytes_set_utf8": addBytesSetUtf8(module, name, bytesDataPointer());
			case "__bytes_compare": addBytesCompare(module, name, bytesDataPointer());
			// -1 outside the bytes, which no byte is: std.bytes.BytesBounds.get throws on it.
			case "__bytes_get": addBytesLoad(module, name, I32, I32Load8U(0), bytesDataPointer(), null, 1, -1);
			case "getU8": addBytesLoad(module, name, I32, I32Load8U(0), bytesDataPointer());
			case "__bytes_try_blit": addBytesBlit(module, name, bytesDataPointer());
			case "getI8": addBytesLoad(module, name, I32, I32Load8S(0), bytesDataPointer());
			case "getU16": addBytesLoad(module, name, I32, I32Load16U(0), bytesDataPointer());
			case "getI16": addBytesLoad(module, name, I32, I32Load16S(0), bytesDataPointer());
			case "__bytes_get_i32": addBytesLoad(module, name, I32, I32Load(0), bytesDataPointer(), null, 4);
			case "getI32": addBytesLoad(module, name, I32, I32Load(0), bytesDataPointer());
			case "__bytes_get_float": addBytesLoad(module, name, F64, F32Load(0), bytesDataPointer(),
				[F64PromoteF32],
				4);
			case "__bytes_get_double": addBytesLoad(module, name, F64, F64Load(0), bytesDataPointer(), null, 8);
			case "getI64": addBytesLoad(module, name, I64, I64Load(0), bytesDataPointer());
			case "getF32": addBytesLoad(module, name, F64, F32Load(0), bytesDataPointer(), [F64PromoteF32]);
			case "getF64": addBytesLoad(module, name, F64, F64Load(0), bytesDataPointer());
			case "setI8", "setU8": addBytesStore(module, name, I32, I32Store8(0), bytesDataPointer());
			case "setI32": addBytesStore(module, name, I32, I32Store(0), bytesDataPointer());
			case "__bytes_try_set": addBytesStore(module, name, I32, I32Store8(0), bytesDataPointer(), null, 1);
			case "__bytes_try_set_i32": addBytesStore(module, name, I32, I32Store(0), bytesDataPointer(), null,
				4);
			case "__bytes_try_set_float": addBytesStore(module, name, F64, F32Store(0), bytesDataPointer(),
				[F32DemoteF64], 4);
			case "__bytes_try_set_double": addBytesStore(module, name, F64, F64Store(0), bytesDataPointer(),
				null,
				8);
			case "setI16", "setU16": addBytesStore(module, name, I32, I32Store16(0), bytesDataPointer());
			case "setI64": addBytesStore(module, name, I64, I64Store(0), bytesDataPointer());
			case "setF32": addBytesStore(module, name, F64, F32Store(0), bytesDataPointer(), [F32DemoteF64]);
			case "setF64": addBytesStore(module, name, F64, F64Store(0), bytesDataPointer());
			case "__bytes_get_data": addBytesData(module, name, bytesDataPointer());
			case "__bytes_to_string": addBytesToString(module, name, allocator, bytesDataPointer());
			case "__bytes_get_string": addBytesSlice(module, name, allocator, bytesDataPointer(), true);
			case "__string_from_bytes": addBytesPrefix(module, name, allocator, bytesDataPointer());
			case "structCopy": addStructCopy(module, name, bytesDataPointer());
			case "structCopyPointer": addStructCopyPointer(module, name, allocator, bytesDataPointer());
			case "structSetBorrowedBytes": addStructSetBorrowedBytes(module, name, bytesDataPointer());
			case "structStorage": addStructStorage(module, name, allocator);
			case "structGetRoots": addStructGetRoots(module, name);
			case "structSetRoots": addStructSetRoots(module, name);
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
			case "structSetUtf8": addStructSetUtf8(module, name, allocator, bytesDataPointer());
			default: null;
		};
	}

	/** The one body every `__closure_receiver_if_match` native shares. */
	static inline final CLOSURE_RECEIVER_QUERY = "$closure-receiver-if-match";

	static inline final STRING_SPLIT_SUBSTRING = "$string-split-byte-substring";
	static inline final MAP_FIND_PREFIX = "__haxeon_map_find_";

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
	static function addAsciiString(module:WasmModule, name:String, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			length = builder.parameter("length", 0),
			result = builder.local("result", I32);
		builder.localGet(length);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(builder -> builder.emit(Unreachable), _ -> {});
		builder.localGet(length);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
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
	static function addSetAscii(module:WasmModule, name:String):Int {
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
				If(null),
				Unreachable,
				End,
				LocalGet(0),
				LocalGet(1),
				I32Add,
				LocalGet(2),
				I32Store8(WasmLayout.STRING_DATA_OFFSET),
				Return
			]));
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

	static function addBytesLength(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [],
			[
				LocalGet(0),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				Return
			]));

	static function addBytesCompare(module:WasmModule, name:String, bytesDataPointer:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			left = builder.parameter("left", 0),
			right = builder.parameter("right", 1),
			leftLength = builder.local("leftLength", I32),
			rightLength = builder.local("rightLength", I32),
			index = builder.local("index", I32),
			result = builder.local("result", I32),
			leftByte = builder.local("leftByte", I32),
			rightByte = builder.local("rightByte", I32);
		builder.localGet(left);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(leftLength);
		builder.localGet(right);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(rightLength);
		builder.i32Const(0);
		builder.localSet(index);
		builder.i32Const(0);
		builder.localSet(result);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(leftLength);
				builder.emit(I32LtS);
				builder.i32Eqz();
				builder.localGet(index);
				builder.localGet(rightLength);
				builder.emit(I32LtS);
				builder.i32Eqz();
				builder.emit(I32Or);
				builder.emit(BrIf(1));
				builder.localGet(left);
				builder.call(builder.functionRef(bytesDataPointer));
				builder.localGet(index);
				builder.i32Add();
				builder.emit(I32Load8U(0));
				builder.localSet(leftByte);
				builder.localGet(right);
				builder.call(builder.functionRef(bytesDataPointer));
				builder.localGet(index);
				builder.i32Add();
				builder.emit(I32Load8U(0));
				builder.localSet(rightByte);
				builder.localGet(leftByte);
				builder.localGet(rightByte);
				builder.emit(I32Eq);
				builder.i32Eqz();
				builder.if_(builder -> {
					builder.localGet(leftByte);
					builder.localGet(rightByte);
					builder.emit(I32LtS);
					builder.ifElse(builder -> {
						builder.i32Const(-1);
						builder.localSet(result);
					}, builder -> {
						builder.i32Const(1);
						builder.localSet(result);
					});
					builder.emit(Br(2));
				});
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(index);
				builder.emit(Br(0));
			});
		});
		builder.localGet(result);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.localGet(leftLength);
			builder.localGet(rightLength);
			builder.emit(I32LtS);
			builder.ifElse(builder -> {
				builder.i32Const(-1);
				builder.localSet(result);
			}, builder -> {
				builder.localGet(rightLength);
				builder.localGet(leftLength);
				builder.emit(I32LtS);
				builder.if_(builder -> {
					builder.i32Const(1);
					builder.localSet(result);
				});
			});
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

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
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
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
		builder.emitAll(countUnits(result, () -> builder.local("units-" + builder.locals.length, I32)));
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
	static function addBytesSetUtf8(module:WasmModule, name:String, bytesDataPointer:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: []}),
			bytes = builder.parameter("bytes", 0),
			position = builder.parameter("position", 1),
			text = builder.parameter("text", 2),
			length = builder.local("length", I32);
		builder.localGet(text);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(length);
		bytesRangeCheck(builder, bytes, position, length);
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
			stringResult:Bool):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0),
			offset = builder.parameter("offset", 1),
			length = builder.parameter("length", 2),
			result = builder.local("result", I32);
		bytesRangeCheck(builder, bytes, offset, length);
		builder.localGet(length);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(stringResult ? Bytes : ManagedBytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.localGet(length);
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		if (stringResult) {
			// Counted once the bytes are in.
			builder.i32Const(0);
			builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		} else {
			builder.localGet(length);
			builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		}
		builder.localGet(result);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(bytes);
		builder.call(builder.functionRef(bytesDataPointer));
		builder.localGet(offset);
		builder.i32Add();
		builder.localGet(length);
		builder.emit(MemoryCopy);
		if (stringResult)
			builder.emitAll(countUnits(result, () -> builder.local("units-" + builder.locals.length, I32)));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addBytesView(module:WasmModule, name:String, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0),
			offset = builder.parameter("offset", 1),
			length = builder.parameter("length", 2),
			owner = builder.local("owner", I32),
			dataOffset = builder.local("dataOffset", I32),
			roots = builder.local("roots", I32),
			result = builder.local("result", I32);
		bytesRangeCheck(builder, bytes, offset, length);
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
			length:WasmLocalRef):Void {
		builder.localGet(offset);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.if_(builder -> builder.emit(Unreachable));
		builder.localGet(length);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.if_(builder -> builder.emit(Unreachable));
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(offset);
		builder.emit(I32LtS);
		builder.if_(builder -> builder.emit(Unreachable));
		builder.localGet(bytes);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(offset);
		builder.i32Sub();
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.if_(builder -> builder.emit(Unreachable));
	}

	static function addBytesPrefix(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			bytes = builder.parameter("bytes", 0),
			length = builder.parameter("length", 1),
			result = builder.local("result", I32);
		builder.localGet(length);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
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
		builder.emitAll(countUnits(result, () -> builder.local("units-" + builder.locals.length, I32)));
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
	static function addStructSetRoots(module:WasmModule, name:String):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: []}, [],
			[
				LocalGet(0),
				I32Load(WasmLayout.BYTES_VIEW_MARKER_OFFSET),
				I32Const(WasmLayout.BYTES_VIEW_MAGIC),
				I32Eq,
				I32Eqz,
				If(null),
				Unreachable,
				End,
				LocalGet(0),
				LocalGet(1),
				I32Store(WasmLayout.BYTES_VIEW_ROOTS_OFFSET)
			]));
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

	static function addStructSetUtf8(module:WasmModule, name:String, allocator:Int, bytesDataPointer:Int):Int {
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
		builder.if_(builder -> builder.emit(Unreachable));
		builder.localGet(input);
		builder.i32Eqz();
		builder.ifElse(builder -> {
			builder.localGet(nullable);
			builder.i32Eqz();
			builder.if_(builder -> builder.emit(Unreachable));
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
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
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
		builder.emitAll(countUnits(result, () -> builder.local("units-" + builder.locals.length, I32)));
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

	public static function mapKeyType(mapName:String):IrType
		return StringTools.startsWith(mapName, "map_string_") ? Bytes : I32;

	public static function mapValueType(mapName:String):IrType
		return if (StringTools.endsWith(mapName,
			"_i32")) I32;
	else if (StringTools.endsWith(mapName,
		"_i64")) I64;
	else if (StringTools.endsWith(mapName,
		"_bool")) Bool;
	else if (StringTools.endsWith(mapName,
		"_f64")) F64;
	else if (StringTools.endsWith(mapName,
		"_bytes")) Bytes;
	else if (StringTools.endsWith(mapName, "_ref")) Dyn;
	else throw new InternalError('Unknown Wasm map value ABI "$mapName"');

	public static function mapEntrySize(valueType:IrType):Int
		return (switch (valueType) {
			case F64: true;
			default: false;
		}) || (switch (valueType) {
			case I64: true;
			default: false;
		}) ? 16 : 8;

	public static function mapValueOffset(valueType:IrType):Int
		return (switch (valueType) {
			case F64: true;
			default: false;
		}) || (switch (valueType) {
			case I64: true;
			default: false;
		}) ? 8 : 4;

	/** The key comparison of a map's operations: string equality for String keys, none (0) otherwise. */
	static function mapStringEqual(context:WasmLinearContext, keyType:IrType):Int
		return switch keyType {
			case Bytes: context.runtimeFunction("__string_equal");
			default: 0;
		};

	static function addMapRuntimeFunction(context:WasmLinearContext, name:String, mapName:String,
			operation:String):Int {
		var module = context.module,
			allocator = context.allocatorFunction,
			keyType = mapKeyType(mapName),
			valueType = mapValueType(mapName),
			stringEqual = mapStringEqual(context, keyType);
		var entrySize = mapEntrySize(valueType),
			valueOffset = mapValueOffset(valueType);
		function find():Int
			return context.runtimeFunction(MAP_FIND_PREFIX + mapName);
		function arrayAllocator(elementType:IrType):Int
			return context.runtimeFunction(switch elementType {
				case F64: "__array_alloc_f64";
				case I64: "__array_alloc_i64";
				default: "__array_alloc_i32";
			});
		return switch operation {
			case "alloc": addMapAlloc(module, name, mapName, entrySize, allocator);
			case "set": addMapSet(module, name, keyType, valueType, entrySize, valueOffset, allocator, stringEqual);
			case "exists": addMapExists(module, name, keyType, valueType, stringEqual, find());
			case "get": addMapGet(module, name, keyType, valueType, entrySize, valueOffset, allocator, stringEqual,
				find());
			case "index": addMapIndex(module, name, keyType, find());
			case "value": addMapValue(module, name, valueType, entrySize, valueOffset);
			case "keys": addMapProjection(module, name, keyType, entrySize, 0, allocator, arrayAllocator(keyType));
			case "values": addMapProjection(module, name, valueType, entrySize, valueOffset, allocator,
				arrayAllocator(valueType));
			case "remove": addMapRemove(module, name, keyType, valueType, entrySize, stringEqual, find());
			case "clear": addMapClear(module, name);
			case "copy": addMapCopy(module, name, mapName, entrySize, allocator);
			case "size": addMapSize(module, name);
			default: throw new InternalError('Unknown Wasm map operation "$operation"');
		};
	}

	static function addMapAlloc(module:WasmModule, name:String, mapName:String, entrySize:Int, allocator:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [], results: [I32]}, [
			{type: I32},
			{type: I32}
		], [
			I32Const(WasmLayout.MAP_HEADER_SIZE),
			Call(allocator),
			LocalTee(0),
			I32Const(module.runtimeTypeId(Abstract(mapName))),
			I32Store(0),
			LocalGet(0),
			I32Const(0),
			I32Store(WasmLayout.MAP_COUNT_OFFSET),
			LocalGet(0),
			I32Const(8),
			I32Store(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Const(entrySize * 8),
			Call(allocator),
			LocalSet(1),
			LocalGet(1),
			I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
			I32Sub,
			I32Const(WasmLayout.GC_BLOCK_LINK_OFFSET),
			I32Add,
			LocalGet(0),
			I32Store(0),
			LocalGet(0),
			LocalGet(1),
			I32Store(WasmLayout.MAP_ENTRIES_OFFSET),
			LocalGet(0),
			Return
		]));
	}

	static function mapEntryAddress(entriesLocal:Int, indexLocal:Int, entrySize:Int):Array<WasmInstruction>
		return [
			LocalGet(entriesLocal),
			LocalGet(indexLocal),
			I32Const(entrySize),
			I32Mul,
			I32Add
		];

	public static function append(body:Array<WasmInstruction>, instructions:Array<WasmInstruction>):Void
		for (instruction in instructions)
			body.push(instruction);

	static function mapKeyCompare(keyType:IrType, stringEqual:Int):Array<WasmInstruction>
		return (switch (keyType) {
			case Bytes: true;
			default: false;
		}) ? [LocalGet(1), Call(stringEqual),] : [LocalGet(1), I32Eq];

	static function loadMapValue(type:IrType, offset:Int):WasmInstruction
		return (switch (type) {
			case F64: true;
			default: false;
		}) ? F64Load(offset) : (switch (type) {
			case I64: true;
			default: false;
		}) ? I64Load(offset) : I32Load(offset);

	static function storeMapValue(type:IrType, offset:Int):WasmInstruction
		return (switch (type) {
			case F64: true;
			default: false;
		}) ? F64Store(offset) : (switch (type) {
			case I64: true;
			default: false;
		}) ? I64Store(offset) : I32Store(offset);

	static function addMapFind(module:WasmModule, name:String, keyType:IrType, valueType:IrType, stringEqual:Int):Int {
		var entrySize = mapEntrySize(valueType),
			builder = new WasmFunctionBuilder(name, {
				parameters: [I32, WasmModuleSupport.requireValueType(keyType)],
				results: [I32]
			}),
			map = builder.parameter("map", 0),
			key = builder.parameter("key", 1),
			index = builder.local("index", I32),
			entries = builder.local("entries", I32);
		builder.i32Const(0);
		builder.localSet(index);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(map);
				builder.emit(I32Load(WasmLayout.MAP_COUNT_OFFSET));
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(map);
					builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
					builder.localSet(entries);
					builder.localGet(entries);
					builder.localGet(index);
					builder.i32Const(entrySize);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(I32Load(0));
					builder.localGet(key);
					if ((switch (keyType) {
						case Bytes: true;
						default: false;
					}))
						builder.call(builder.functionRef(stringEqual));
					else
						builder.emit(I32Eq);
					builder.if_(builder -> {
						builder.localGet(index);
						builder.return_();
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
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addMapSet(module:WasmModule, name:String, keyType:IrType, valueType:IrType, entrySize:Int,
			valueOffset:Int, allocator:Int,
			stringEqual:Int):Int {
		var type:WasmFunctionType = {
			parameters: [
				I32,
				WasmModuleSupport.requireValueType(keyType),
				WasmModuleSupport.requireValueType(valueType)
			],
			results: []
		};
		var builder = new WasmFunctionBuilder(name, type),
			map = builder.parameter("map", 0),
			key = builder.parameter("key", 1),
			value = builder.parameter("value", 2),
			index = builder.local("index", I32),
			entries = builder.local("entries", I32),
			count = builder.local("count", I32),
			capacity = builder.local("capacity", I32),
			newCapacity = builder.local("newCapacity", I32),
			newEntries = builder.local("newEntries", I32);
		builder.i32Const(0);
		builder.localSet(index);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(map);
				builder.emit(I32Load(WasmLayout.MAP_COUNT_OFFSET));
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(map);
					builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
					builder.localSet(entries);
					builder.localGet(entries);
					builder.localGet(index);
					builder.i32Const(entrySize);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(I32Load(0));
					builder.localGet(key);
					if ((switch (keyType) {
						case Bytes: true;
						default: false;
					}))
						builder.call(builder.functionRef(stringEqual));
					else
						builder.emit(I32Eq);
					builder.if_(builder -> {
						builder.localGet(entries);
						builder.localGet(index);
						builder.i32Const(entrySize);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.localGet(key);
						builder.emit(I32Store(0));
						builder.localGet(entries);
						builder.localGet(index);
						builder.i32Const(entrySize);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.localGet(value);
						builder.emit(storeMapValue(valueType, valueOffset));
						builder.return_();
					});
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(index);
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(2)));
			});
		});
		builder.localGet(map);
		builder.emit(I32Load(WasmLayout.MAP_COUNT_OFFSET));
		builder.localSet(count);
		builder.localGet(map);
		builder.emit(I32Load(WasmLayout.MAP_CAPACITY_OFFSET));
		builder.localSet(capacity);
		builder.localGet(count);
		builder.localGet(capacity);
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(capacity);
			builder.i32Const(2);
			builder.emit(I32Mul);
			builder.localSet(newCapacity);
			builder.localGet(newCapacity);
			builder.i32Const(entrySize);
			builder.emit(I32Mul);
			builder.call(builder.functionRef(allocator));
			builder.localSet(newEntries);
			builder.localGet(newEntries);
			builder.localGet(map);
			builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
			builder.localGet(count);
			builder.i32Const(entrySize);
			builder.emit(I32Mul);
			builder.emit(MemoryCopy);
			builder.localGet(newEntries);
			builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
			builder.i32Sub();
			builder.i32Const(WasmLayout.GC_BLOCK_LINK_OFFSET);
			builder.i32Add();
			builder.localGet(map);
			builder.emit(I32Store(0));
			builder.localGet(map);
			builder.localGet(newEntries);
			builder.emit(I32Store(WasmLayout.MAP_ENTRIES_OFFSET));
			builder.localGet(map);
			builder.localGet(newCapacity);
			builder.emit(I32Store(WasmLayout.MAP_CAPACITY_OFFSET));
		});
		builder.localGet(map);
		builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
		builder.localSet(entries);
		builder.localGet(entries);
		builder.localGet(count);
		builder.i32Const(entrySize);
		builder.emit(I32Mul);
		builder.i32Add();
		builder.localGet(key);
		builder.emit(I32Store(0));
		builder.localGet(entries);
		builder.localGet(count);
		builder.i32Const(entrySize);
		builder.emit(I32Mul);
		builder.i32Add();
		builder.localGet(value);
		builder.emit(storeMapValue(valueType, valueOffset));
		builder.localGet(map);
		builder.localGet(count);
		builder.i32Const(1);
		builder.i32Add();
		builder.emit(I32Store(WasmLayout.MAP_COUNT_OFFSET));
		return module.addFunction(builder.finish());
	}

	static function addMapExists(module:WasmModule, name:String, keyType:IrType, valueType:IrType, stringEqual:Int,
			find:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, WasmModuleSupport.requireValueType(keyType)],
			results: [I32]
		}, [],
			[
				LocalGet(0),
				LocalGet(1),
				Call(find),
				I32Const(-1),
				I32Eq,
				I32Eqz,
				Return
			]));

	/** The entry holding a key, or -1: with `value`, a lookup of a scalar value that boxes nothing. */
	static function addMapIndex(module:WasmModule, name:String, keyType:IrType, find:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, WasmModuleSupport.requireValueType(keyType)],
			results: [I32]
		}, [], [
			LocalGet(0),
			LocalGet(1),
			Call(find),
			Return
		]));

	/** The value of an entry `index` found. */
	static function addMapValue(module:WasmModule, name:String, valueType:IrType, entrySize:Int, valueOffset:Int):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {
			parameters: [I32, I32],
			results: [WasmModuleSupport.requireValueType(valueType)]
		}, [], [
			LocalGet(0),
			I32Load(WasmLayout.MAP_ENTRIES_OFFSET),
			LocalGet(1),
			I32Const(entrySize),
			I32Mul,
			I32Add,
			loadMapValue(valueType, valueOffset),
			Return
		]));

	static function addMapGet(module:WasmModule, name:String, keyType:IrType, valueType:IrType, entrySize:Int,
			valueOffset:Int, allocator:Int,
			stringEqual:Int, find:Int):Int {
		var type:WasmFunctionType = {parameters: [I32, WasmModuleSupport.requireValueType(keyType)], results: [I32]},
			builder = new WasmFunctionBuilder(name, type),
			map = builder.parameter("map", 0),
			key = builder.parameter("key", 1),
			index = builder.local("index", I32),
			entries = builder.local("entries", I32),
			result = builder.local("result", I32);
		builder.localGet(map);
		builder.localGet(key);
		builder.call(builder.functionRef(find));
		builder.localSet(index);
		builder.localGet(index);
		builder.i32Const(-1);
		builder.emit(I32Eq);
		builder.ifElse(builder -> {
			builder.i32Const(0);
			builder.localSet(result);
		}, builder -> {
			builder.localGet(map);
			builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
			builder.localSet(entries);
			if ((switch (valueType) {
				case I32: true;
				default: false;
			}) || (switch (valueType) {
				case Bool: true;
				default: false;
			})) {
				builder.i32Const(WasmLayout.DYN_I32_SIZE);
				builder.call(builder.functionRef(allocator));
				builder.localSet(result);
				builder.localGet(result);
				builder.i32Const(module.runtimeTypeId(valueType));
				builder.emit(I32Store(0));
				builder.localGet(result);
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.emit(I32Load(valueOffset));
				builder.emit(I32Store(WasmLayout.DYN_PAYLOAD_OFFSET));
			} else if ((switch (valueType) {
				case F64: true;
				default: false;
			})) {
				builder.i32Const(WasmLayout.DYN_F64_SIZE);
				builder.call(builder.functionRef(allocator));
				builder.localSet(result);
				builder.localGet(result);
				builder.i32Const(module.runtimeTypeId(F64));
				builder.emit(I32Store(0));
				builder.localGet(result);
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.emit(F64Load(valueOffset));
				builder.emit(F64Store(WasmLayout.DYN_PAYLOAD_OFFSET));
			} else if ((switch (valueType) {
				case I64: true;
				default: false;
			})) {
				builder.i32Const(WasmLayout.DYN_I64_SIZE);
				builder.call(builder.functionRef(allocator));
				builder.localSet(result);
				builder.localGet(result);
				builder.i32Const(module.runtimeTypeId(I64));
				builder.emit(I32Store(0));
				builder.localGet(result);
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.emit(I64Load(valueOffset));
				builder.emit(I64Store(WasmLayout.DYN_PAYLOAD_OFFSET));
			} else {
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.emit(loadMapValue(valueType, valueOffset));
				builder.localSet(result);
			}
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addMapProjection(module:WasmModule, name:String, elementType:IrType, entrySize:Int, valueOffset:Int,
			allocator:Int,
			arrayAllocator:Int):Int {
		var stride = WasmLayout.arrayStride(elementType),
			builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			map = builder.parameter("map", 0),
			array = builder.local("array", I32),
			entries = builder.local("entries", I32),
			index = builder.local("index", I32);
		builder.localGet(map);
		builder.emit(I32Load(WasmLayout.MAP_COUNT_OFFSET));
		builder.call(builder.functionRef(arrayAllocator));
		builder.localSet(array);
		// Allocators are shared by stride; record the projected element type itself.
		builder.localGet(array);
		builder.i32Const(module.runtimeTypeId(WasmLinearArrays.storageElementType(elementType)));
		builder.emit(I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET));
		builder.localGet(map);
		builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
		builder.localSet(entries);
		builder.i32Const(0);
		builder.localSet(index);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(map);
				builder.emit(I32Load(WasmLayout.MAP_COUNT_OFFSET));
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(index);
					builder.i32Const(stride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.localGet(entries);
					builder.localGet(index);
					builder.i32Const(entrySize);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(loadMapValue(elementType, valueOffset));
					builder.emit(storeMapValue(elementType, 0));
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(index);
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(2)));
			});
		});
		builder.localGet(array);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addMapRemove(module:WasmModule, name:String, keyType:IrType, valueType:IrType, entrySize:Int,
			stringEqual:Int, find:Int):Int {
		var builder = new WasmFunctionBuilder(name, {
			parameters: [I32, WasmModuleSupport.requireValueType(keyType)],
			results: [I32]
		}),
			map = builder.parameter("map", 0),
			key = builder.parameter("key", 1),
			index = builder.local("index", I32),
			entries = builder.local("entries", I32),
			count = builder.local("count", I32),
			tailCount = builder.local("tailCount", I32);
		builder.localGet(map);
		builder.localGet(key);
		builder.call(builder.functionRef(find));
		builder.localTee(index);
		builder.i32Const(-1);
		builder.emit(I32Eq);
		builder.ifElse(builder -> {
			builder.i32Const(0);
		}, builder -> {
			builder.localGet(map);
			builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
			builder.localSet(entries);
			builder.localGet(map);
			builder.emit(I32Load(WasmLayout.MAP_COUNT_OFFSET));
			builder.localSet(count);
			builder.localGet(count);
			builder.localGet(index);
			builder.i32Sub();
			builder.i32Const(1);
			builder.i32Sub();
			builder.localSet(tailCount);
			builder.i32Const(0);
			builder.localGet(tailCount);
			builder.emit(I32LtS);
			builder.if_(builder -> {
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.localGet(entries);
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Add();
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.i32Add();
				builder.localGet(tailCount);
				builder.i32Const(entrySize);
				builder.emit(I32Mul);
				builder.emit(MemoryCopy);
			});
			builder.localGet(map);
			builder.localGet(count);
			builder.i32Const(1);
			builder.i32Sub();
			builder.emit(I32Store(WasmLayout.MAP_COUNT_OFFSET));
			builder.i32Const(1);
		}, I32);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addMapClear(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: []}, [],
			[
				LocalGet(0),
				I32Const(0),
				I32Store(WasmLayout.MAP_COUNT_OFFSET)
			]));

	/** A new map with the same entries: header and entries block allocated like addMapAlloc, then the used entries copied. */
	static function addMapCopy(module:WasmModule, name:String, mapName:String, entrySize:Int, allocator:Int):Int {
		// Locals: 0 = source, 1 = new map, 2 = new entries block.
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [
			{type: I32},
			{type: I32}
		], [
			I32Const(WasmLayout.MAP_HEADER_SIZE),
			Call(allocator),
			LocalSet(1),
			LocalGet(1),
			I32Const(module.runtimeTypeId(Abstract(mapName))),
			I32Store(0),
			LocalGet(1),
			LocalGet(0),
			I32Load(WasmLayout.MAP_COUNT_OFFSET),
			I32Store(WasmLayout.MAP_COUNT_OFFSET),
			LocalGet(1),
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Store(WasmLayout.MAP_CAPACITY_OFFSET),
			LocalGet(0),
			I32Load(WasmLayout.MAP_CAPACITY_OFFSET),
			I32Const(entrySize),
			I32Mul,
			Call(allocator),
			LocalSet(2),
			LocalGet(2),
			I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
			I32Sub,
			I32Const(WasmLayout.GC_BLOCK_LINK_OFFSET),
			I32Add,
			LocalGet(1),
			I32Store(0),
			LocalGet(2),
			LocalGet(0),
			I32Load(WasmLayout.MAP_ENTRIES_OFFSET),
			LocalGet(0),
			I32Load(WasmLayout.MAP_COUNT_OFFSET),
			I32Const(entrySize),
			I32Mul,
			MemoryCopy,
			LocalGet(1),
			LocalGet(2),
			I32Store(WasmLayout.MAP_ENTRIES_OFFSET),
			LocalGet(1),
			Return
		]));
	}

	static function addMapSize(module:WasmModule, name:String):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32], results: [I32]}, [],
			[
				LocalGet(0),
				I32Load(WasmLayout.MAP_COUNT_OFFSET),
				Return
			]));

	static function addDynamicInt(module:WasmModule, name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			value = builder.parameter("value", 0),
			dynamicTypes:Array<IrType> = WasmNumberBoxes.members(I32).concat([Bool]);
		builder.localGet(value);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.return_();
		});
		for (type in dynamicTypes) {
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.i32Const(module.runtimeTypeId(type));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.localGet(value);
				builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
				builder.return_();
			});
		}
		idIn(builder, builder -> {
			builder.localGet(value);
			builder.emit(I32Load(0));
		}, familyIds(module, F64));
		builder.if_(builder -> {
			builder.localGet(value);
			builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
			builder.emit(I32FromF64);
			builder.return_();
		});
		idIn(builder, builder -> {
			builder.localGet(value);
			builder.emit(I32Load(0));
		}, familyIds(module, I64));
		builder.if_(builder -> {
			builder.localGet(value);
			builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
			builder.emit(I32WrapI64);
			builder.return_();
		});
		builder.emit(Unreachable);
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

	/** Replaces the box type id in `typeId` by its family's when it is a width's (WasmNumberBoxes). */
	static function toFamily(module:WasmModule, builder:WasmFunctionBuilder, typeId:WasmLocalRef):Void
		for (width in WasmNumberBoxes.WIDTHS) {
			builder.localGet(typeId);
			builder.i32Const(module.runtimeTypeId(width));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.i32Const(module.runtimeTypeId(WasmNumberBoxes.family(width)));
				builder.localSet(typeId);
			});
		}

	/** The type ids of the boxes in the family of the core box `core` (WasmNumberBoxes). */
	static function familyIds(module:WasmModule, core:IrType):Array<Int>
		return [for (member in WasmNumberBoxes.members(core)) module.runtimeTypeId(member)];

	static function addDynamicIsObject(module:WasmModule, name:String, program:IrProgram):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			value = builder.parameter("value", 0);
		for (object in program.objects) {
			builder.localGet(value);
			builder.i32Const(module.runtimeTypeId(Obj(object.name)));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.i32Const(1);
				builder.return_();
			});
		}
		for (enumDecl in program.enums) {
			builder.localGet(value);
			builder.i32Const(module.runtimeTypeId(Enum(enumDecl.name)));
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
			module.runtimeTypeId(Abstract("native_callback")),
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

	public static function addTypeTest(module:WasmModule, name:String, program:IrProgram):Int {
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
									builder.i32Const(module.runtimeTypeId(Abstract("realtime_iterator")));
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
			if (name != "__std_is_exact_type")
				for (target in WasmNumberBoxes.TYPES) {
					var sources = [
						for (source in WasmNumberBoxes.TYPES)
							if (!IrTypeIdentity.same(source, target) && WasmNumberBoxes.widens(source, target))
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
			if (name != "__std_is_exact_type")
				for (object in program.objects) {
					var accepted = [module.runtimeTypeId(Obj(object.name))];
					var interfaceNames:Array<String> = object.interfaces.copy();
					var base = object.base;
					while (base != null) {
						accepted.push(module.runtimeTypeId(Obj(base)));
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
						accepted.push(module.runtimeTypeId(Virtual(interfaceName)));
						for (declaration in program.interfaces)
							if (declaration.name == interfaceName)
								for (parent in declaration.bases)
									interfaceNames.push(parent);
					}
					builder.localGet(value);
					builder.emit(I32Load(0));
					builder.i32Const(module.runtimeTypeId(Obj(object.name)));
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

	static function addStringCharCodeAt(module:WasmModule, name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]});
		var result = builder.local("code", I32);
		builder.emitAll(compiler.backend.wasm.WasmUtf16Strings.charCodeAt(utf8String(0),
			() -> builder.local("utf16-" + builder.locals.length, I32), 1, result));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/**
	 * A string's byte at an offset, -1 outside it: std.text.Storage reads a string at its byte offsets, which are what a
	 * TextIndex holds on Wasm (ADR 0012).
	 */
	static function addStringByteAt(module:WasmModule, name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]});
		builder.emitAll([
			LocalGet(1),
			I32Const(0),
			I32LtS,
			LocalGet(0),
			I32Load(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(1),
			I32LeS,
			I32Or
		]);
		builder.if_(builder -> {
			builder.i32Const(-1);
			builder.return_();
		});
		builder.emitAll(stringByteAt(0, 1));
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** A new string of the bytes from `start` to `end` of a string, offsets std.text.Storage has checked. */
	static function addStringByteSlice(module:WasmModule, name:String, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			size = builder.local("size", I32),
			result = builder.local("result", I32);
		builder.emitAll([
			LocalGet(2),
			LocalGet(1),
			I32Sub,
			LocalSet(size),
			LocalGet(size),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			Call(allocator),
			LocalSet(result),
			LocalGet(result),
			I32Const(module.runtimeTypeId(Bytes)),
			I32Store(0),
			LocalGet(result),
			LocalGet(size),
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(result),
			I32Const(0),
			I32Store(WasmLayout.STRING_UNITS_OFFSET),
			LocalGet(result),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(0),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(1),
			I32Add,
			LocalGet(size),
			MemoryCopy
		]);
		builder.emitAll(countUnits(result, () -> builder.local("units-" + builder.locals.length, I32), 0));
		builder.emitAll([LocalGet(result), Return]);
		return module.addFunction(builder.finish());
	}

	/** The string in local `source` for WasmUtf16Strings, with the count of UTF-16 units its header holds. */
	static function utf8String(source:Int):compiler.backend.wasm.WasmUtf16Strings.Utf8String
		return {
			byteLength: [LocalGet(source), I32Load(WasmLayout.STRING_LENGTH_OFFSET)],
			byteAt: index -> stringByteAt(source, index),
			units: [LocalGet(source), I32Load(WasmLayout.STRING_UNITS_OFFSET)]
		};

	/**
	 * Stores the count of UTF-16 units of the string in local `target`, whose bytes are written: its byte length when it
	 * is a slice of `asciiSource` and that string is ASCII, else counted from the bytes.
	 */
	static function countUnits(target:Int, allocate:Void->Int, ?asciiSource:Int):Array<WasmInstruction> {
		var units = allocate(),
			body = compiler.backend.wasm.WasmUtf16Strings.count([
				LocalGet(target),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET)
			],
				index -> stringByteAt(target, index), allocate, units);
		if (asciiSource != null)
			body = [
				LocalGet(asciiSource),
				I32Load(WasmLayout.STRING_UNITS_OFFSET),
				LocalGet(asciiSource),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				I32Eq,
				If(null),
				LocalGet(target),
				I32Load(WasmLayout.STRING_LENGTH_OFFSET),
				LocalSet(units),
				Else
			].concat(body).concat([End]);
		return body.concat([LocalGet(target), LocalGet(units), I32Store(WasmLayout.STRING_UNITS_OFFSET)]);
	}

	static function stringByteAt(source:Int, index:Int):Array<WasmInstruction>
		return [
			LocalGet(source),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(index),
			I32Add,
			I32Load8U(0)
		];

	/** Copies a borrowed, NUL-terminated native UTF-8 value into a managed string. */
	public static function addCStringCopy(module:WasmModule, allocator:Int):Int {
		// Locals 1 and 2 hold the length and the copy; the count of its units takes the rest.
		var nextLocal = 3;
		return module.addFunction(WasmFunctionBuilder.fromRaw("__haxeon_cstring_copy", {
			parameters: [I32],
			results: [I32]
		}, [for (_ in 0...7) {type: I32}], [
			LocalGet(0),
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			I32Const(0),
			LocalSet(1),
			Block(null),
			Loop(null),
			LocalGet(0),
			LocalGet(1),
			I32Add,
			I32Load8U(0),
			I32Eqz,
			BrIf(1),
			LocalGet(1),
			I32Const(1),
			I32Add,
			LocalSet(1),
			Br(0),
			End,
			End,
			LocalGet(1),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			Call(allocator),
			LocalSet(2),
			LocalGet(2),
			I32Const(module.runtimeTypeId(Bytes)),
			I32Store(0),
			LocalGet(2),
			LocalGet(1),
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(2),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(0),
			LocalGet(1),
			MemoryCopy
		].concat(countUnits(2, () -> nextLocal++)).concat([
			LocalGet(2),
			Return
		])));
	}

	/** Concatenates two strings; a null operand is written as "null" (`nullString`, its static data), as Haxe does. */
	public static function addStringConcat(module:WasmModule, name:String, allocator:Int, nullString:Int):Int {
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]}, [
			{type: I32},
			{type: I32},
			{type: I32}
		], [
			LocalGet(0),
			I32Eqz,
			If(null),
			I32Const(nullString),
			LocalSet(0),
			End,
			LocalGet(1),
			I32Eqz,
			If(null),
			I32Const(nullString),
			LocalSet(1),
			End,
			LocalGet(0),
			I32Load(WasmLayout.STRING_LENGTH_OFFSET),
			LocalSet(2),
			LocalGet(1),
			I32Load(WasmLayout.STRING_LENGTH_OFFSET),
			LocalSet(3),
			LocalGet(2),
			LocalGet(3),
			I32Add,
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			Call(allocator),
			LocalSet(4),
			LocalGet(4),
			I32Const(module.runtimeTypeId(Bytes)),
			I32Store(0),
			LocalGet(4),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(0),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(2),
			MemoryCopy,
			LocalGet(4),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(2),
			I32Add,
			LocalGet(1),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(3),
			MemoryCopy,
			LocalGet(4),
			LocalGet(2),
			LocalGet(3),
			I32Add,
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(4),
			LocalGet(0),
			I32Load(WasmLayout.STRING_UNITS_OFFSET),
			LocalGet(1),
			I32Load(WasmLayout.STRING_UNITS_OFFSET),
			I32Add,
			I32Store(WasmLayout.STRING_UNITS_OFFSET),
			LocalGet(4),
			Return
		]));
	}

	/** Copy a linear-memory UTF-8 byte string while folding ASCII letters. */
	static function addStringCase(module:WasmModule, name:String, allocator:Int, lowercase:Bool):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			source = builder.parameter("source", 0),
			length = builder.local("length", I32),
			result = builder.local("result", I32),
			index = builder.local("index", I32),
			byte = builder.local("byte", I32);
		builder.localGet(source);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(length);
		builder.localGet(length);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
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
		builder.localGet(source);
		builder.emit(I32Load(WasmLayout.STRING_UNITS_OFFSET));
		builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		builder.localGet(result);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(source);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(length);
		builder.emit(MemoryCopy);
		builder.i32Const(0);
		builder.localSet(index);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(length);
				builder.emit(I32LtS);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				builder.localGet(result);
				builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
				builder.i32Add();
				builder.localGet(index);
				builder.i32Add();
				builder.emit(I32Load8U(0));
				builder.localSet(byte);
				builder.localGet(byte);
				builder.i32Const(lowercase ? 65 : 97);
				builder.emit(I32LtS);
				builder.i32Eqz();
				builder.localGet(byte);
				builder.i32Const(lowercase ? 90 : 122);
				builder.emit(I32LeS);
				builder.emit(I32And);
				builder.if_(builder -> {
					builder.localGet(result);
					builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
					builder.i32Add();
					builder.localGet(index);
					builder.i32Add();
					builder.localGet(byte);
					builder.i32Const(lowercase ? 32 : -32);
					builder.i32Add();
					builder.emit(I32Store8(0));
				});
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(index);
				builder.emit(Br(0));
			});
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** `indexOf` and `lastIndexOf` without a start index: the search that takes one, from the first unit or the end. */
	static function addStringSearchWithoutStart(module:WasmModule, name:String, search:Int, reverse:Bool):Int
		return module.addFunction(WasmFunctionBuilder.fromRaw(name, {parameters: [I32, I32], results: [I32]}, [], [
			LocalGet(0),
			LocalGet(1),
			// A start past the end searches from the end.
			I32Const(reverse ? 0x7fffffff : 0),
			Call(search),
			Return
		]));

	/**
	 * String.indexOf or, with `reverse`, lastIndexOf from a start index: forward, a negative start searches from 0 and a start
	 * past the end finds nothing; in reverse, a negative start finds nothing and a start past the end searches from the end.
	 */
	static function addStringSearch(module:WasmModule, name:String, reverse:Bool):Int {
		var b = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			result = b.local("result", I32);
		b.emitAll([
			LocalGet(0),
			I32Eqz,
			LocalGet(1),
			I32Eqz,
			I32Or,
			If(null),
			I32Const(-1),
			Return,
			End
		]);
		b.emitAll(compiler.backend.wasm.WasmUtf16Strings.indexOf(utf8String(0), utf8String(1),
			() -> b.local("search-" + b.locals.length, I32), 2, reverse, result));
		b.emitAll([LocalGet(result), Return]);
		return module.addFunction(b.finish());
	}

	static function addStringSubstring(module:WasmModule, name:String, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]});
		var result = builder.local("result", I32);
		builder.emitAll(compiler.backend.wasm.WasmUtf16Strings.substring(utf8String(0),
			() -> builder.local("utf16-" + builder.locals.length, I32), 1, 2, size -> [
				LocalGet(size),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				Call(allocator),
				LocalSet(result)
			], (sourceOffset, targetOffset, size) -> [
				LocalGet(result),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(targetOffset),
				I32Add,
				LocalGet(0),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(sourceOffset),
				I32Add,
				LocalGet(size),
				MemoryCopy
			], (offset, byte) -> [
				LocalGet(result),
				I32Const(WasmLayout.STRING_DATA_OFFSET),
				I32Add,
				LocalGet(offset),
				I32Add,
				LocalGet(byte),
				I32Store8(0)
			], (size, units) -> [
				LocalGet(result),
				I32Const(module.runtimeTypeId(Bytes)),
				I32Store(0),
				LocalGet(result),
				LocalGet(size),
				I32Store(WasmLayout.STRING_LENGTH_OFFSET),
				LocalGet(result),
				LocalGet(units),
				I32Store(WasmLayout.STRING_UNITS_OFFSET)
			]));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addStringByteSubstring(module:WasmModule, name:String, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: [I32]}),
			source = builder.parameter("source", 0),
			startArg = builder.parameter("start", 1),
			endArg = builder.parameter("end", 2),
			length = builder.local("length", I32),
			start = builder.local("startValue", I32),
			end = builder.local("endValue", I32),
			result = builder.local("result", I32);
		builder.localGet(source);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(length);
		builder.localGet(startArg);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.ifElse(builder -> builder.i32Const(0), builder -> builder.localGet(startArg), I32);
		builder.localSet(start);
		builder.localGet(endArg);
		builder.localGet(start);
		builder.emit(I32LtS);
		builder.ifElse(builder -> builder.localGet(start), builder -> builder.localGet(endArg), I32);
		builder.localSet(end);
		builder.localGet(start);
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.ifElse(builder -> builder.localGet(start), builder -> builder.localGet(length), I32);
		builder.localSet(start);
		builder.localGet(end);
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.ifElse(builder -> builder.localGet(end), builder -> builder.localGet(length), I32);
		builder.localSet(end);
		builder.localGet(end);
		builder.localGet(start);
		builder.emit(I32LtS);
		builder.ifElse(builder -> builder.localGet(start), builder -> builder.localGet(end), I32);
		builder.localSet(end);
		builder.localGet(end);
		builder.localGet(start);
		builder.emit(I32Sub);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.localGet(end);
		builder.localGet(start);
		builder.emit(I32Sub);
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.i32Const(0);
		builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		builder.localGet(result);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(source);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(start);
		builder.i32Add();
		builder.localGet(end);
		builder.localGet(start);
		builder.emit(I32Sub);
		builder.emit(MemoryCopy);
		builder.emitAll(countUnits(result, () -> builder.local("units-" + builder.locals.length, I32), source));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addStringSplit(module:WasmModule, name:String, allocator:Int, substring:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			source = builder.parameter("source", 0),
			separator = builder.parameter("separator", 1),
			sourceLength = builder.local("sourceLength", I32),
			separatorLength = builder.local("separatorLength", I32),
			result = builder.local("result", I32),
			data = builder.local("data", I32),
			capacity = builder.local("capacity", I32),
			count = builder.local("count", I32),
			scan = builder.local("scan", I32),
			start = builder.local("start", I32),
			separatorIndex = builder.local("separatorIndex", I32),
			step = builder.local("step", I32),
			firstByte = builder.local("firstByte", I32),
			part = builder.local("part", I32);

		builder.localGet(source);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(sourceLength);
		builder.localGet(separator);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(separatorLength);

		// At most sourceLength + 1 parts can be produced. Allocate the backing
		// storage once so split does not depend on the array push runtime helper.
		builder.i32Const(WasmLayout.ARRAY_HEADER_SIZE);
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Array(Dyn)));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET));
		builder.localGet(result);
		builder.i32Const(0);
		builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localGet(result);
		builder.localGet(sourceLength);
		builder.i32Const(1);
		builder.i32Add();
		builder.localTee(capacity);
		builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
		builder.localGet(capacity);
		builder.i32Const(4);
		builder.emit(I32Mul);
		builder.call(builder.functionRef(allocator));
		builder.localSet(data);
		WasmLinearGc.appendGcContainerOwner(builder.body, data, result);
		builder.localGet(result);
		builder.localGet(data);
		builder.emit(I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET));

		builder.i32Const(0);
		builder.localSet(count);
		builder.i32Const(0);
		builder.localSet(scan);
		builder.i32Const(0);
		builder.localSet(start);
		builder.localGet(separatorLength);
		builder.i32Eqz();
		builder.ifElse(builder -> {
			// Haxe splits an empty separator at UTF-8 code-point boundaries.
			builder.block(builder -> {
				builder.loop(builder -> {
					builder.localGet(scan);
					builder.localGet(sourceLength);
					builder.emit(I32LtS);
					builder.i32Eqz();
					builder.emit(BrIf(1));
					builder.localGet(source);
					builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
					builder.i32Add();
					builder.localGet(scan);
					builder.i32Add();
					builder.emit(I32Load8U(0));
					builder.localSet(firstByte);
					builder.localGet(firstByte);
					builder.i32Const(240);
					builder.emit(I32LtS);
					builder.i32Eqz();
					builder.ifElse(builder -> {
						builder.i32Const(4);
						builder.localSet(step);
					}, builder -> {
						builder.localGet(firstByte);
						builder.i32Const(224);
						builder.emit(I32LtS);
						builder.i32Eqz();
						builder.ifElse(builder -> {
							builder.i32Const(3);
							builder.localSet(step);
						}, builder -> {
							builder.localGet(firstByte);
							builder.i32Const(192);
							builder.emit(I32LtS);
							builder.i32Eqz();
							builder.ifElse(builder -> {
								builder.i32Const(2);
								builder.localSet(step);
							}, builder -> {
								builder.i32Const(1);
								builder.localSet(step);
							});
						});
					});
					builder.localGet(scan);
					builder.localSet(start);
					builder.localGet(scan);
					builder.localGet(step);
					builder.i32Add();
					builder.localSet(scan);
					appendLinearSplitPart(builder, source, result, data, count, start, scan, part, substring);
					builder.emit(Br(0));
				});
			});
		}, builder -> {
			builder.block(builder -> {
				builder.loop(builder -> {
					builder.localGet(scan);
					builder.localGet(separatorLength);
					builder.i32Add();
					builder.localGet(sourceLength);
					builder.emit(I32LeS);
					builder.i32Eqz();
					builder.emit(BrIf(1));
					builder.i32Const(0);
					builder.localSet(separatorIndex);
					builder.block(builder -> {
						builder.loop(builder -> {
							builder.localGet(separatorIndex);
							builder.localGet(separatorLength);
							builder.emit(I32LtS);
							builder.i32Eqz();
							builder.emit(BrIf(1));
							builder.localGet(source);
							builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
							builder.i32Add();
							builder.localGet(scan);
							builder.i32Add();
							builder.localGet(separatorIndex);
							builder.i32Add();
							builder.emit(I32Load8U(0));
							builder.localGet(separator);
							builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
							builder.i32Add();
							builder.localGet(separatorIndex);
							builder.i32Add();
							builder.emit(I32Load8U(0));
							builder.emit(I32Eq);
							builder.i32Eqz();
							builder.emit(BrIf(1));
							builder.localGet(separatorIndex);
							builder.i32Const(1);
							builder.i32Add();
							builder.localSet(separatorIndex);
							builder.emit(Br(0));
						});
					});
					builder.localGet(separatorIndex);
					builder.localGet(separatorLength);
					builder.emit(I32Eq);
					builder.ifElse(builder -> {
						appendLinearSplitPart(builder, source, result, data, count, start, scan, part, substring);
						builder.localGet(scan);
						builder.localGet(separatorLength);
						builder.i32Add();
						builder.localSet(scan);
						builder.localGet(scan);
						builder.localSet(start);
					}, builder -> {
						builder.localGet(scan);
						builder.i32Const(1);
						builder.i32Add();
						builder.localSet(scan);
					});
					builder.emit(Br(0));
				});
			});
			appendLinearSplitPart(builder, source, result, data, count, start, sourceLength, part, substring);
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function appendLinearSplitPart(builder:WasmFunctionBuilder, source:WasmLocalRef, result:WasmLocalRef,
			data:WasmLocalRef, count:WasmLocalRef,
			start:WasmLocalRef, end:WasmLocalRef, part:WasmLocalRef, substring:Int):Void {
		builder.localGet(source);
		builder.localGet(start);
		builder.localGet(end);
		builder.call(builder.functionRef(substring));
		builder.localSet(part);
		builder.localGet(data);
		builder.localGet(count);
		builder.i32Const(4);
		builder.emit(I32Mul);
		builder.i32Add();
		builder.localGet(part);
		builder.emit(I32Store(0));
		builder.localGet(count);
		builder.i32Const(1);
		builder.i32Add();
		builder.localSet(count);
		builder.localGet(result);
		builder.localGet(count);
		builder.emit(I32Store(WasmLayout.ARRAY_LENGTH_OFFSET));
	}

	static function addStringCharAt(module:WasmModule, name:String, substring:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]});
		var size = builder.local("size", I32),
			start = builder.local("start", I32),
			end = builder.local("end", I32);
		builder.emitAll(compiler.backend.wasm.WasmUtf16Strings.length(utf8String(0),
			() -> builder.local("utf16-" + builder.locals.length, I32), size));
		builder.emitAll([
			I32Const(0),
			LocalSet(start),
			I32Const(0),
			LocalSet(end),
			LocalGet(1),
			I32Const(0),
			I32LtS,
			I32Eqz,
			LocalGet(1),
			LocalGet(size),
			I32LtS,
			I32And,
			If(null),
			LocalGet(1),
			LocalSet(start),
			LocalGet(1),
			I32Const(1),
			I32Add,
			LocalSet(end),
			End,
			LocalGet(0),
			LocalGet(start),
			LocalGet(end),
			Call(substring),
			Return
		]);
		return module.addFunction(builder.finish());
	}

	static function addStringFromCharCode(module:WasmModule, name:String, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			result = builder.local("result", I32);
		builder.i32Const(1);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.i32Const(1);
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.i32Const(1);
		builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		builder.localGet(result);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.localGet(0);
		builder.emit(I32Store8(0));
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	public static function addIntToString(module:WasmModule, name:String, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			value = builder.parameter("value", 0),
			number = builder.local("number", I32),
			digitCount = builder.local("digitCount", I32),
			isNegative = builder.local("isNegative", I32),
			result = builder.local("result", I32),
			lastIndex = builder.local("lastIndex", I32),
			digit = builder.local("digit", I32),
			character = builder.local("character", I32);
		builder.localGet(value);
		builder.localSet(number);
		builder.i32Const(0);
		builder.localSet(digitCount);
		builder.localGet(value);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.localSet(isNegative);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(digitCount);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(digitCount);
				builder.localGet(number);
				builder.i32Const(10);
				builder.emit(I32DivS);
				builder.localTee(number);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				builder.emit(Br(0));
			});
		});
		builder.localGet(digitCount);
		builder.localGet(isNegative);
		builder.i32Add();
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.localGet(digitCount);
		builder.localGet(isNegative);
		builder.i32Add();
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.localGet(digitCount);
		builder.localGet(isNegative);
		builder.i32Add();
		builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		builder.localGet(value);
		builder.localSet(number);
		builder.localGet(digitCount);
		builder.localGet(isNegative);
		builder.i32Add();
		builder.i32Const(1);
		builder.i32Sub();
		builder.localSet(lastIndex);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(digitCount);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				builder.localGet(number);
				builder.i32Const(10);
				builder.emit(I32RemS);
				builder.localSet(digit);
				builder.localGet(number);
				builder.i32Const(10);
				builder.emit(I32DivS);
				builder.localSet(number);
				builder.localGet(result);
				builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
				builder.i32Add();
				builder.localGet(lastIndex);
				builder.i32Add();
				builder.localGet(isNegative);
				builder.ifElse(builder -> {
					builder.i32Const(48);
					builder.localGet(digit);
					builder.i32Sub();
					builder.localSet(character);
				}, builder -> {
					builder.i32Const(48);
					builder.localGet(digit);
					builder.i32Add();
					builder.localSet(character);
				});
				builder.localGet(character);
				builder.emit(I32Store8(0));
				builder.localGet(digitCount);
				builder.i32Const(1);
				builder.i32Sub();
				builder.localSet(digitCount);
				builder.localGet(lastIndex);
				builder.i32Const(1);
				builder.i32Sub();
				builder.localSet(lastIndex);
				builder.emit(Br(0));
			});
		});
		builder.localGet(isNegative);
		builder.if_(builder -> {
			builder.localGet(result);
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
			builder.i32Add();
			builder.i32Const(45);
			builder.emit(I32Store8(0));
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/**
	 * Int64 parsing as `strtoll` accepts it (`native/runtime/int64.c`): leading whitespace, an optional
	 * sign, then decimal digits to the end. Digits accumulate negatively so the minimum value parses;
	 * null, empty, malformed and out-of-range input fail.
	 */
	static function addInt64Parse(module:WasmModule, name:String, failure:WasmLinearFailure):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I64]}),
			text = builder.parameter("text", 0),
			length = builder.local("length", I32),
			index = builder.local("index", I32),
			character = builder.local("character", I32),
			negative = builder.local("negative", I32),
			digit = builder.local("digit", I64),
			value = builder.local("value", I64),
			minimum = builder.local("minimum", I64),
			limit = builder.local("limit", I64);
		// I64Const takes a 32-bit operand: build Int64.MIN and MIN / 10 at run time.
		builder.emit(I64Const(1));
		builder.emit(I64Const(63));
		builder.emit(I64Shl);
		builder.localTee(minimum);
		builder.emit(I64Const(10));
		builder.emit(I64DivS);
		builder.localSet(limit);
		function loadCharacter(builder:WasmFunctionBuilder):Void {
			builder.localGet(text);
			builder.localGet(index);
			builder.i32Add();
			builder.emit(I32Load8U(WasmLayout.STRING_DATA_OFFSET));
			builder.localSet(character);
		}
		function whenIndexBelowLength(builder:WasmFunctionBuilder):Void {
			builder.localGet(index);
			builder.localGet(length);
			builder.emit(I32LtS);
		}
		builder.localGet(text);
		builder.i32Eqz();
		builder.if_(failure.emit);
		builder.localGet(text);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(length);
		// Skip ASCII whitespace: space and \t through \r.
		builder.block(builder -> {
			builder.loop(builder -> {
				whenIndexBelowLength(builder);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				loadCharacter(builder);
				builder.localGet(character);
				builder.i32Const(32);
				builder.emit(I32Eq);
				builder.localGet(character);
				builder.i32Const(9);
				builder.i32Sub();
				builder.i32Const(5);
				builder.emit(I32LtS);
				builder.localGet(character);
				builder.i32Const(9);
				builder.emit(I32LtS);
				builder.i32Eqz();
				builder.emit(I32And);
				builder.emit(I32Or);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(index);
				builder.emit(Br(0));
			});
		});
		whenIndexBelowLength(builder);
		builder.if_(builder -> {
			loadCharacter(builder);
			builder.localGet(character);
			builder.i32Const(45);
			builder.emit(I32Eq);
			builder.localSet(negative);
			builder.localGet(negative);
			builder.localGet(character);
			builder.i32Const(43);
			builder.emit(I32Eq);
			builder.emit(I32Or);
			builder.if_(builder -> {
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(index);
			});
		});
		// At least one digit is required.
		whenIndexBelowLength(builder);
		builder.i32Eqz();
		builder.if_(failure.emit);
		builder.block(builder -> {
			builder.loop(builder -> {
				whenIndexBelowLength(builder);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				loadCharacter(builder);
				builder.localGet(character);
				builder.i32Const(48);
				builder.i32Sub();
				builder.localTee(character);
				builder.i32Const(10);
				builder.emit(I32LtS);
				builder.localGet(character);
				builder.i32Const(0);
				builder.emit(I32LtS);
				builder.i32Eqz();
				builder.emit(I32And);
				builder.i32Eqz();
				builder.if_(failure.emit);
				builder.localGet(character);
				builder.emit(I64ExtendI32S);
				builder.localSet(digit);
				// value * 10 - digit must stay >= Int64.MIN.
				builder.localGet(value);
				builder.localGet(limit);
				builder.emit(I64LtS);
				builder.if_(failure.emit);
				builder.localGet(value);
				builder.emit(I64Const(10));
				builder.emit(I64Mul);
				builder.localTee(value);
				builder.localGet(minimum);
				builder.localGet(digit);
				builder.emit(I64Add);
				builder.emit(I64LtS);
				builder.if_(failure.emit);
				builder.localGet(value);
				builder.localGet(digit);
				builder.emit(I64Sub);
				builder.localSet(value);
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(index);
				builder.emit(Br(0));
			});
		});
		builder.localGet(negative);
		builder.ifElse(builder -> builder.localGet(value), builder -> {
			builder.localGet(value);
			builder.localGet(minimum);
			builder.emit(I64Eq);
			builder.if_(failure.emit);
			builder.emit(I64Const(0));
			builder.localGet(value);
			builder.emit(I64Sub);
		}, I64);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** String.startsWith / endsWith: a null string counts as empty, as in `native/runtime/strings.c`. */
	static function addStringAffix(module:WasmModule, name:String, suffix:Bool, failure:WasmLinearFailure):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			value = builder.parameter("value", 0),
			affix = builder.parameter("affix", 1),
			valueLength = builder.local("valueLength", I32),
			affixLength = builder.local("affixLength", I32),
			start = builder.local("start", I32),
			index = builder.local("index", I32);
		for (entry in [{string: value, length: valueLength}, {string: affix, length: affixLength}]) {
			builder.localGet(entry.string);
			builder.i32Eqz();
			builder.ifElse(builder -> builder.i32Const(0), builder -> {
				builder.localGet(entry.string);
				builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
			}, I32);
			builder.localSet(entry.length);
		}
		builder.localGet(valueLength);
		builder.localGet(affixLength);
		builder.emit(I32LtS);
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.return_();
		});
		if (suffix) {
			builder.localGet(valueLength);
			builder.localGet(affixLength);
			builder.i32Sub();
			builder.localSet(start);
		}
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(affixLength);
				builder.emit(I32LtS);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				builder.localGet(value);
				builder.localGet(start);
				builder.i32Add();
				builder.localGet(index);
				builder.i32Add();
				builder.emit(I32Load8U(WasmLayout.STRING_DATA_OFFSET));
				builder.localGet(affix);
				builder.localGet(index);
				builder.i32Add();
				builder.emit(I32Load8U(WasmLayout.STRING_DATA_OFFSET));
				builder.emit(I32Eq);
				builder.if_(builder -> {
					builder.localGet(index);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(index);
					builder.emit(Br(1));
				});
				builder.i32Const(0);
				builder.return_();
			});
		});
		builder.i32Const(1);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** The runtime function that prints a UInt64's bits in decimal. */
	static inline final UNSIGNED_64_TO_STRING = "__haxeon_u64_to_string";

	/** A UInt64's bits in decimal: their digits by unsigned division, counted first to size the string. */
	static function addUnsigned64ToString(module:WasmModule, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(UNSIGNED_64_TO_STRING, {parameters: [I64], results: [I32]}),
			value = builder.parameter("value", 0),
			digitCount = builder.local("digitCount", I32),
			number = builder.local("number", I64),
			result = builder.local("result", I32),
			index = builder.local("index", I32);
		builder.localGet(value);
		builder.localSet(number);
		builder.i32Const(1);
		builder.localSet(digitCount);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(number);
				builder.emit(I64Const(10));
				builder.emit(I64LtU);
				builder.emit(BrIf(1));
				builder.localGet(number);
				builder.emit(I64Const(10));
				builder.emit(I64DivU);
				builder.localSet(number);
				builder.localGet(digitCount);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(digitCount);
				builder.emit(Br(0));
			});
		});
		builder.localGet(digitCount);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
		builder.i32Add();
		builder.call(builder.functionRef(allocator));
		builder.localSet(result);
		builder.localGet(result);
		builder.i32Const(module.runtimeTypeId(Bytes));
		builder.emit(I32Store(0));
		builder.localGet(result);
		builder.localGet(digitCount);
		builder.emit(I32Store(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localGet(result);
		builder.localGet(digitCount);
		builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		builder.localGet(value);
		builder.localSet(number);
		builder.localGet(digitCount);
		builder.localSet(index);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Sub();
				builder.localSet(index);
				builder.localGet(result);
				builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
				builder.i32Add();
				builder.localGet(index);
				builder.i32Add();
				builder.localGet(number);
				builder.emit(I64Const(10));
				builder.emit(I64RemU);
				builder.emit(I32WrapI64);
				builder.i32Const(48);
				builder.i32Add();
				builder.emit(I32Store8(0));
				builder.localGet(number);
				builder.emit(I64Const(10));
				builder.emit(I64DivU);
				builder.localSet(number);
				builder.localGet(index);
				builder.emit(BrIf(0));
			});
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addInt64ToString(module:WasmModule, name:String, allocator:Int):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I64], results: [I32]}),
			value = builder.parameter("value", 0),
			isNegative = builder.local("isNegative", I32),
			digitCount = builder.local("digitCount", I32),
			number = builder.local("number", I64),
			result = builder.local("result", I32),
			length = builder.local("length", I32),
			index = builder.local("index", I32),
			character = builder.local("character", I32);
		builder.localGet(value);
		builder.emit(I64Const(0));
		builder.emit(I64LtS);
		builder.localSet(isNegative);
		builder.localGet(isNegative);
		builder.ifElse(builder -> {
			builder.localGet(value);
		}, builder -> {
			builder.emit(I64Const(0));
			builder.localGet(value);
			builder.emit(I64Sub);
		}, I64);
		builder.localSet(number);
		builder.i32Const(1);
		builder.localSet(digitCount);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(number);
				builder.emit(I64Const(-10));
				builder.emit(I64LeS);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				builder.localGet(number);
				builder.emit(I64Const(10));
				builder.emit(I64DivS);
				builder.localSet(number);
				builder.localGet(digitCount);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(digitCount);
				builder.emit(Br(0));
			});
		});
		builder.localGet(isNegative);
		builder.ifElse(builder -> {
			builder.localGet(value);
		}, builder -> {
			builder.emit(I64Const(0));
			builder.localGet(value);
			builder.emit(I64Sub);
		}, I64);
		builder.localSet(number);
		builder.localGet(digitCount);
		builder.localGet(isNegative);
		builder.i32Add();
		builder.localTee(length);
		builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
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
		builder.emit(I32Store(WasmLayout.STRING_UNITS_OFFSET));
		builder.localGet(digitCount);
		builder.i32Const(1);
		builder.i32Sub();
		builder.localGet(isNegative);
		builder.i32Add();
		builder.localSet(index);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.i32Const(0);
				builder.localGet(number);
				builder.emit(I64Const(10));
				builder.emit(I64RemS);
				builder.emit(I32WrapI64);
				builder.i32Sub();
				builder.i32Const(48);
				builder.i32Add();
				builder.localSet(character);
				builder.localGet(result);
				builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
				builder.i32Add();
				builder.localGet(index);
				builder.i32Add();
				builder.localGet(character);
				builder.emit(I32Store8(0));
				builder.localGet(number);
				builder.emit(I64Const(10));
				builder.emit(I64DivS);
				builder.localSet(number);
				builder.localGet(number);
				builder.emit(I64Eqz);
				builder.emit(BrIf(1));
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Sub();
				builder.localSet(index);
				builder.emit(Br(0));
			});
		});
		builder.localGet(isNegative);
		builder.if_(builder -> {
			builder.localGet(result);
			builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
			builder.i32Add();
			builder.i32Const(45);
			builder.emit(I32Store8(0));
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function dynamicString(module:WasmModule, name:String, strings:Map<String, Int>, program:IrProgram,
			integerString:Int, int64String:Int, unsigned64String:Int,
			?floatString:Int, ?functions:Map<String, Int>, ?enumTable:Int = 0, ?enumRows:Int = 0,
			?enumPayloads:Bool = false):WasmFunction {
		var nullString = requiredStringOffset(strings, "null"),
			objectString = requiredStringOffset(strings, "Object"),
			trueString = requiredStringOffset(strings, "true"),
			falseString = requiredStringOffset(strings, "false"),
			dynamicTypes:Array<IrType> = [I64, F64, Bytes, I32];
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			value = builder.parameter("value", 0);
		builder.localGet(value);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(nullString);
			builder.return_();
		});
		// A UInt64 prints unsigned; any other width's box as its family's (WasmNumberBoxes).
		builder.localGet(value);
		builder.emit(I32Load(0));
		builder.i32Const(module.runtimeTypeId(U64));
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(value);
			builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
			builder.call(builder.functionRef(unsigned64String));
			builder.return_();
		});
		for (type in dynamicTypes) {
			idIn(builder, builder -> {
				builder.localGet(value);
				builder.emit(I32Load(0));
			}, [for (member in WasmNumberBoxes.members(type)) module.runtimeTypeId(member)]);
			builder.if_(builder -> {
				builder.localGet(value);
				switch type {
					case I64:
						builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.call(builder.functionRef(int64String));
					case F64:
						if (floatString == null)
							builder.emit(Unreachable);
						else {
							builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
							builder.call(builder.functionRef(floatString));
						}
					case Bytes:
					default:
						builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.call(builder.functionRef(integerString));
				}
				builder.return_();
			});
		}
		// Enum payload recursion must retain Std.string's array behavior too.
		var arrayString = functions == null ? null : functions.get(StdlibNames.VALUE_TEXT_OF_ARRAY);
		if (arrayString != null) {
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.i32Const(module.runtimeTypeId(Array(Dyn)));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.localGet(value);
				builder.call(builder.functionRef(arrayString));
				builder.return_();
			});
		}
		if (functions != null)
			emitMapStrings(builder, value, module, program, strings, functions, integerString, int64String,
				floatString);
		// Objects print through their class's toString, or their class name without one, as on HL.
		// Method indices exist only after user functions are declared (finalizeDynamicString).
		for (object in program.objects) {
			var method = IrReachability.stringMethod(program, object.name),
				methodIndex = method == null || functions == null ? null : functions.get(method);
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.i32Const(module.runtimeTypeId(Obj(object.name)));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				if (methodIndex != null) {
					builder.localGet(value);
					builder.call(builder.functionRef(methodIndex));
				} else
					builder.i32Const(requiredStringOffset(strings, object.name));
				builder.return_();
			});
		}
		builder.localGet(value);
		builder.emit(I32Load(0));
		builder.i32Const(module.runtimeTypeId(Bool));
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(value);
			builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
			builder.ifElse(builder -> {
				builder.i32Const(trueString);
			}, builder -> {
				builder.i32Const(falseString);
			}, I32);
			builder.return_();
		});
		if (enumRows > 0 && functions != null)
			emitEnumString(builder, value, enumTable, enumRows, strings, integerString, int64String, floatString,
				functions, enumPayloads);
		// Keep dynamic object stringification total. Some objects can arrive
		// through generated/native boundaries without appearing in the program's
		// concrete object table; they still follow the standard "Object" fallback.
		builder.i32Const(objectString);
		builder.return_();
		return builder.finish();
	}

	/** The native map kinds a program uses, each named as its natives are (`map_string_i32`). */
	public static function programMapNames(program:IrProgram):Array<String> {
		var names:Array<String> = [];
		for (native in program.natives) {
			var parts = WasmModuleSupport.mapNativeParts(native.name);
			if (parts != null && names.indexOf(parts.mapName) < 0)
				names.push(parts.mapName);
		}
		names.sort(Reflect.compare);
		return names;
	}

	/**
	 * A native map prints as a map does, `[key => value, ...]` (`ValueText.ofEntries`): one loop over its entries for each
	 * map kind the program uses, reading keys and values as that kind stores them.
	 */
	static function emitMapStrings(builder:WasmFunctionBuilder, value:WasmLocalRef, module:WasmModule,
			program:IrProgram,
			strings:Map<String, Int>, functions:Map<String, Int>, integerString:Int, int64String:Int,
			floatString:Null<Int>):Void {
		var mapNames = programMapNames(program);
		if (mapNames.length == 0)
			return;
		var concat = functions.get("__string_concat"),
			recursive = functions.get("__std_string");
		if (concat == null || recursive == null)
			throw new InternalError("Dynamic map text needs __string_concat and __std_string");
		var result = builder.local("mapResult", I32),
			index = builder.local("mapIndex", I32),
			entry = builder.local("mapEntry", I32);
		function append(part:WasmFunctionBuilder->Void):Void {
			builder.localGet(result);
			part(builder);
			builder.call(builder.functionRef(concat));
			builder.localSet(result);
		}
		function constant(text:String):WasmFunctionBuilder->Void
			return builder -> builder.i32Const(requiredStringOffset(strings, text));
		for (mapName in mapNames) {
			var keyType = mapKeyType(mapName),
				valueType = mapValueType(mapName),
				entrySize = mapEntrySize(valueType),
				valueOffset = mapValueOffset(valueType);
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.i32Const(module.runtimeTypeId(Abstract(mapName)));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.i32Const(requiredStringOffset(strings, "["));
				builder.localSet(result);
				builder.i32Const(0);
				builder.localSet(index);
				builder.block(builder -> {
					builder.loop(builder -> {
						builder.localGet(index);
						builder.localGet(value);
						builder.emit(I32Load(WasmLayout.MAP_COUNT_OFFSET));
						builder.emit(I32LtS);
						builder.emit(I32Eqz);
						builder.emit(BrIf(1));
						builder.localGet(index);
						builder.if_(builder -> append(constant(", ")));
						builder.localGet(value);
						builder.emit(I32Load(WasmLayout.MAP_ENTRIES_OFFSET));
						builder.localGet(index);
						builder.i32Const(entrySize);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.localSet(entry);
						append(builder -> {
							builder.localGet(entry);
							builder.emit(I32Load(0));
							switch keyType {
								case Bytes:
								default: builder.call(builder.functionRef(integerString));
							}
						});
						append(constant(" => "));
						append(builder -> {
							builder.localGet(entry);
							builder.emit(loadMapValue(valueType, valueOffset));
							switch valueType {
								case I64:
									builder.call(builder.functionRef(int64String));
								case F64:
									if (floatString == null)
										throw new InternalError("Dynamic map text needs the float formatter");
									builder.call(builder.functionRef(floatString));
								case Bool:
									builder.ifElse(builder -> builder.i32Const(requiredStringOffset(strings, "true")),
										builder -> builder.i32Const(requiredStringOffset(strings, "false")), I32);
								case Bytes:
								case Dyn:
									builder.call(builder.functionRef(recursive));
								default:
									builder.call(builder.functionRef(integerString));
							}
						});
						builder.localGet(index);
						builder.i32Const(1);
						builder.i32Add();
						builder.localSet(index);
						builder.emit(Br(0));
					});
				});
				append(constant("]"));
				builder.localGet(result);
				builder.return_();
			});
		}
	}

	/**
	 * Complete dynamic stringification after user functions have been assigned
	 * Wasm indices, allowing the runtime helper to call the shared float formatter.
	 */
	/** Scan static constructor and field descriptors using one formatter for every enum. */
	static function emitEnumString(builder:WasmFunctionBuilder, value:WasmLocalRef, table:Int, rows:Int,
			strings:Map<String, Int>, integerString:Int,
			int64String:Int, floatString:Null<Int>, functions:Map<String, Int>, hasPayloads:Bool):Void {
		var concat = functions.get("__string_concat"),
			recursive = functions.get("__std_string");
		var row = builder.local("enumRow", I32),
			cursor = builder.local("enumCursor", I32),
			field = builder.local("enumField", I32),
			count = builder.local("enumCount", I32),
			kind = builder.local("enumKind", I32),
			address = builder.local("enumAddress", I32),
			result = builder.local("enumResult", I32),
			part = builder.local("enumPart", I32),
			tag = builder.local("enumTag", I32);
		builder.i32Const(table);
		builder.localSet(row);
		builder.i32Const(rows);
		builder.localSet(count);
		builder.block(b -> b.loop(b -> {
			b.localGet(count);
			b.i32Eqz();
			b.emit(BrIf(1));
			b.localGet(row);
			b.emit(I32Load(0));
			b.localGet(value);
			b.emit(I32Load(0));
			b.emit(I32Eq);
			b.localGet(value);
			b.emit(I32Load(WasmLayout.HEADER_SIZE));
			b.localSet(tag);
			b.localGet(tag);
			b.i32Const(0);
			b.emit(I32LtS);
			b.i32Eqz();
			b.emit(I32And);
			b.localGet(tag);
			b.localGet(row);
			b.emit(I32Load(4));
			b.emit(I32LtS);
			b.emit(I32And);
			b.if_(b -> {
				b.localGet(row);
				b.emit(I32Load(8));
				b.localGet(tag);
				b.i32Const(8);
				b.emit(I32Mul);
				b.i32Add();
				b.localSet(cursor);
				b.localGet(cursor);
				b.emit(I32Load(0));
				b.localSet(result);
				b.localGet(cursor);
				b.emit(I32Load(4));
				b.localSet(cursor);
				b.localGet(cursor);
				b.i32Eqz();
				b.if_(b -> {
					b.localGet(result);
					b.return_();
				});
				if (!hasPayloads || concat == null || recursive == null) {
					b.emit(Unreachable);
					return;
				}
				b.localGet(cursor);
				b.emit(I32Load(0));
				b.localSet(count);
				b.localGet(cursor);
				b.i32Const(4);
				b.i32Add();
				b.localSet(cursor);
				b.i32Const(0);
				b.localSet(field);
				b.block(b -> b.loop(b -> {
					b.localGet(field);
					b.localGet(count);
					b.emit(I32LtS);
					b.i32Eqz();
					b.emit(BrIf(1));
					b.localGet(field);
					b.if_(b -> {
						b.localGet(result);
						b.i32Const(requiredStringOffset(strings, ","));
						b.call(b.functionRef(concat));
						b.localSet(result);
					});
					b.localGet(cursor);
					b.emit(I32Load(0));
					b.localGet(value);
					b.i32Add();
					b.localSet(address);
					b.localGet(cursor);
					b.emit(I32Load(4));
					b.localSet(kind);
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.REFERENCE);
					b.emit(I32Eq);
					b.if_(b -> {
						b.localGet(address);
						b.emit(I32Load(0));
						b.call(b.functionRef(recursive));
						b.localSet(part);
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.INTEGER);
					b.emit(I32Eq);
					b.if_(b -> {
						b.localGet(address);
						b.emit(I32Load(0));
						b.call(b.functionRef(integerString));
						b.localSet(part);
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.BOOLEAN);
					b.emit(I32Eq);
					b.if_(b -> {
						b.localGet(address);
						b.emit(I32Load(0));
						b.ifElse(b -> b.i32Const(requiredStringOffset(strings, "true")),
							b -> b.i32Const(requiredStringOffset(strings, "false")), I32);
						b.localSet(part);
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.INTEGER64);
					b.emit(I32Eq);
					b.if_(b -> {
						b.localGet(address);
						b.emit(I64Load(0));
						b.call(b.functionRef(int64String));
						b.localSet(part);
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.FLOAT);
					b.emit(I32Eq);
					b.if_(b -> {
						if (floatString == null)
							b.emit(Unreachable);
						else {
							b.localGet(address);
							b.emit(F64Load(0));
							b.call(b.functionRef(floatString));
							b.localSet(part);
						}
					});
					b.localGet(kind);
					b.i32Const(EnumStringDescriptors.TAG);
					b.emit(I32Eq);
					b.if_(b -> {
						b.i32Const(requiredStringOffset(strings, "null"));
						b.localSet(part);
						b.localGet(address);
						b.emit(I32Load(0));
						b.localSet(tag);
						b.localGet(tag);
						b.i32Const(1);
						b.emit(I32LtS);
						b.i32Eqz();
						b.localGet(tag);
						b.localGet(cursor);
						b.emit(I32Load(8));
						b.emit(I32Load(0));
						b.emit(I32LeS);
						b.emit(I32And);
						b.if_(b -> {
							b.localGet(cursor);
							b.emit(I32Load(8));
							b.localGet(tag);
							b.i32Const(4);
							b.emit(I32Mul);
							b.i32Add();
							b.emit(I32Load(0));
							b.localSet(part);
						});
					});
					b.localGet(result);
					b.localGet(part);
					b.call(b.functionRef(concat));
					b.localSet(result);
					b.localGet(cursor);
					b.i32Const(12);
					b.i32Add();
					b.localSet(cursor);
					b.localGet(field);
					b.i32Const(1);
					b.i32Add();
					b.localSet(field);
					b.emit(Br(0));
				}));
				b.localGet(result);
				b.i32Const(requiredStringOffset(strings, ")"));
				b.call(b.functionRef(concat));
				b.return_();
			});
			b.localGet(row);
			b.i32Const(12);
			b.i32Add();
			b.localSet(row);
			b.localGet(count);
			b.i32Const(1);
			b.i32Sub();
			b.localSet(count);
			b.emit(Br(0));
		}));
	}

	/** Static strings used by object and enum dynamic stringification. */
	public static function dynamicStringConstants(program:IrProgram, descriptors:EnumStringDescriptors):Array<String> {
		var result:Array<String> = [for (object in program.objects) object.name];
		if (descriptors.hasPayload) {
			result.push(",");
			result.push(")");
		}
		if (programMapNames(program).length > 0)
			result = result.concat(["[", "]", ", ", " => "]);
		return result.concat(descriptors.names());
	}

	public static function finalizeDynamicString(context:WasmLinearContext):Void {
		var dynamicString = context.functions.get("__std_string"),
			floatString = context.functions.get(StdlibNames.FLOAT_TEXT_FORMAT);
		if (dynamicString == null)
			return;
		var integerString = context.functions.get("__haxeon_i32_to_string"),
			int64String = context.functions.get("__haxeon_i64_to_string"),
			unsigned64String = context.functions.get(UNSIGNED_64_TO_STRING);
		if (integerString == null || int64String == null || unsigned64String == null)
			throw new InternalError("Dynamic string numeric formatters were not registered");
		context.module.setFunction(dynamicString,
			WasmLinearRuntime.dynamicString(context.module, "__std_string", context.strings, context.program,
			integerString, int64String, unsigned64String, floatString,
			context.functions, context.enumStringTable, context.enumStringRows,
			(context.enumStringDescriptors != null && context.enumStringDescriptors.hasPayload)));
	}

	public static function addStringEqual(module:WasmModule, name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			left = builder.parameter("left", 0),
			right = builder.parameter("right", 1),
			leftLength = builder.local("leftLength", I32),
			rightLength = builder.local("rightLength", I32),
			index = builder.local("index", I32),
			result = builder.local("result", I32);
		// Null is distinct from every string, including the empty string.
		builder.localGet(left);
		builder.emit(I32Eqz);
		builder.localGet(right);
		builder.emit(I32Eqz);
		builder.emit(I32Or);
		builder.ifElse(builder -> {
			builder.localGet(left);
			builder.localGet(right);
			builder.emit(I32Eq);
			builder.emit(Return);
		}, builder -> {});
		builder.localGet(left);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(leftLength);
		builder.localGet(right);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(rightLength);
		builder.i32Const(0);
		builder.localSet(index);
		builder.i32Const(0);
		builder.localSet(result);
		builder.localGet(leftLength);
		builder.localGet(rightLength);
		builder.emit(I32Eq);
		builder.ifElse(builder -> {
			builder.i32Const(1);
			builder.localSet(result);
			builder.block(builder -> {
				builder.loop(builder -> {
					builder.localGet(index);
					builder.localGet(leftLength);
					builder.emit(I32LtS);
					builder.ifElse(builder -> {
						builder.localGet(left);
						builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
						builder.i32Add();
						builder.localGet(index);
						builder.i32Add();
						builder.emit(I32Load8U(0));
						builder.localGet(right);
						builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
						builder.i32Add();
						builder.localGet(index);
						builder.i32Add();
						builder.emit(I32Load8U(0));
						builder.emit(I32Eq);
						builder.ifElse(builder -> {
							builder.localGet(index);
							builder.i32Const(1);
							builder.i32Add();
							builder.localSet(index);
							builder.emit(Br(2));
						}, builder -> {
							builder.i32Const(0);
							builder.localSet(result);
							builder.emit(Br(3));
						});
					}, builder -> builder.emit(Br(2)));
				});
			});
		}, builder -> {
			builder.i32Const(0);
			builder.localSet(result);
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	static function addStringCompareFull(module:WasmModule, name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			left = builder.parameter("left", 0),
			right = builder.parameter("right", 1),
			leftLength = builder.local("leftLength", I32),
			rightLength = builder.local("rightLength", I32),
			limit = builder.local("limit", I32),
			index = builder.local("index", I32),
			leftByte = builder.local("leftByte", I32),
			rightByte = builder.local("rightByte", I32),
			result = builder.local("result", I32);
		builder.localGet(left);
		builder.localGet(right);
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.return_();
		});
		builder.localGet(left);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(-1);
			builder.return_();
		});
		builder.localGet(right);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(1);
			builder.return_();
		});
		builder.localGet(left);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(leftLength);
		builder.localGet(right);
		builder.emit(I32Load(WasmLayout.STRING_LENGTH_OFFSET));
		builder.localSet(rightLength);
		builder.localGet(leftLength);
		builder.localGet(rightLength);
		builder.emit(I32LtS);
		builder.ifElse(builder -> {
			builder.localGet(leftLength);
		}, builder -> {
			builder.localGet(rightLength);
		}, I32);
		builder.localSet(limit);
		builder.i32Const(0);
		builder.localSet(index);
		builder.i32Const(0);
		builder.localSet(result);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(index);
				builder.localGet(limit);
				builder.emit(I32LtS);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				builder.localGet(left);
				builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
				builder.i32Add();
				builder.localGet(index);
				builder.i32Add();
				builder.emit(I32Load8U(0));
				builder.localSet(leftByte);
				builder.localGet(right);
				builder.i32Const(WasmLayout.STRING_DATA_OFFSET);
				builder.i32Add();
				builder.localGet(index);
				builder.i32Add();
				builder.emit(I32Load8U(0));
				builder.localSet(rightByte);
				builder.localGet(leftByte);
				builder.localGet(rightByte);
				builder.i32Sub();
				builder.localSet(result);
				builder.localGet(result);
				builder.i32Eqz();
				builder.i32Eqz();
				builder.if_(builder -> builder.emit(Br(2)));
				builder.localGet(index);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(index);
				builder.emit(Br(0));
			});
		});
		builder.localGet(result);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.localGet(leftLength);
			builder.localGet(rightLength);
			builder.i32Sub();
			builder.localSet(result);
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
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

	public static function addDynamicEqual(module:WasmModule, name:String, stringEqual:Int, program:IrProgram):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			left = builder.parameter("left", 0),
			right = builder.parameter("right", 1),
			result = builder.local("result", I32),
			leftType = builder.local("leftType", I32),
			rightType = builder.local("rightType", I32);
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
				idIn(builder, builder -> {
					builder.localGet(left);
					builder.emit(I32Load(0));
				}, familyIds(module, F64));
				builder.ifElse(builder -> {
					builder.localGet(left);
					builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
					builder.localGet(right);
					builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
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
					builder.localGet(left);
					builder.emit(I32Load(0));
					builder.localSet(leftType);
					builder.localGet(right);
					builder.emit(I32Load(0));
					builder.localSet(rightType);
					returnHighUnsignedEqual(module, builder, left, leftType, right, rightType);
					returnHighUnsignedEqual(module, builder, right, rightType, left, leftType);
					// Numbers compare by value whatever their width: a box reads as its family's.
					toFamily(module, builder, leftType);
					toFamily(module, builder, rightType);
					builder.localGet(leftType);
					builder.localGet(rightType);
					builder.emit(I32Eq);
					builder.ifElse(builder -> {
						builder.localGet(leftType);
						builder.i32Const(module.runtimeTypeId(Bytes));
						builder.emit(I32Eq);
						builder.ifElse(builder -> {
							builder.localGet(left);
							builder.localGet(right);
							builder.call(builder.functionRef(stringEqual));
							builder.localSet(result);
						}, builder -> {
							builder.localGet(leftType);
							builder.i32Const(module.runtimeTypeId(I32));
							builder.emit(I32Eq);
							builder.localGet(leftType);
							builder.i32Const(module.runtimeTypeId(RawPtr));
							builder.emit(I32Eq);
							builder.emit(I32Or);
							builder.localGet(leftType);
							builder.i32Const(module.runtimeTypeId(TypeRef));
							builder.emit(I32Eq);
							builder.emit(I32Or);
							builder.localGet(leftType);
							builder.i32Const(module.runtimeTypeId(Abstract("native_callback")));
							builder.emit(I32Eq);
							builder.emit(I32Or);
							builder.ifElse(builder -> {
								builder.localGet(left);
								builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
								builder.localGet(right);
								builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
								builder.emit(I32Eq);
								builder.localSet(result);
							}, builder -> {
								builder.localGet(leftType);
								builder.i32Const(module.runtimeTypeId(Bool));
								builder.emit(I32Eq);
								builder.ifElse(builder -> {
									builder.localGet(left);
									builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
									builder.localGet(right);
									builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
									builder.emit(I32Eq);
									builder.localSet(result);
								}, builder -> {
									builder.localGet(leftType);
									builder.i32Const(module.runtimeTypeId(F64));
									builder.emit(I32Eq);
									builder.ifElse(builder -> {
										builder.localGet(left);
										builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
										builder.localGet(right);
										builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
										builder.emit(F64Eq);
										builder.localSet(result);
									}, builder -> {
										builder.localGet(leftType);
										builder.i32Const(module.runtimeTypeId(I64));
										builder.emit(I32Eq);
										builder.ifElse(builder -> {
											builder.localGet(left);
											builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
											builder.localGet(right);
											builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
											builder.emit(I64Eq);
											builder.localSet(result);
										}, builder -> {
											appendNullaryEnumEqual(module, builder, program, left, right, leftType,
												result);
										});
									});
								});
							});
						});
					}, builder -> {
						// A boxed Int equals a boxed Float of the same value, as Dynamic comparison does in Haxe.
						appendMixedNumberEqual(module, builder, left, right, leftType, rightType, result);
					});
				});
			});
		});
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/**
	 * Returns whether `high` equals `other` when `high` is a UInt64 box past the Int64 range: only a UInt64 of its bits or a
	 * Float of its value does (WasmNumberBoxes).
	 */
	static function returnHighUnsignedEqual(module:WasmModule, builder:WasmFunctionBuilder, high:WasmLocalRef,
			highType:WasmLocalRef, other:WasmLocalRef, otherType:WasmLocalRef):Void {
		builder.localGet(highType);
		builder.i32Const(module.runtimeTypeId(U64));
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(high);
			builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
			builder.emit(I64Const(0));
			builder.emit(I64LtS);
			builder.if_(builder -> {
				builder.localGet(otherType);
				builder.i32Const(module.runtimeTypeId(U64));
				builder.emit(I32Eq);
				builder.ifElse(builder -> {
					builder.localGet(high);
					builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
					builder.localGet(other);
					builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
					builder.emit(I64Eq);
				}, builder -> {
					idIn(builder, builder -> builder.localGet(otherType), familyIds(module, F64));
					builder.ifElse(builder -> {
						builder.localGet(high);
						builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.emit(F64ConvertI64U);
						builder.localGet(other);
						builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.emit(F64Eq);
					}, builder -> builder.i32Const(0), I32);
				}, I32);
				builder.return_();
			});
		});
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
			builder.i32Const(module.runtimeTypeId(Enum(enumDecl.name)));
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

	/**
	 * Boxes of two different number types are equal when their values are: two integers (an Int and an Int64) exactly, an
	 * integer and a Float as doubles, as Dynamic comparison does in Haxe.
	 */
	static function appendMixedNumberEqual(module:WasmModule, builder:WasmFunctionBuilder, left:WasmLocalRef,
			right:WasmLocalRef, leftType:WasmLocalRef,
			rightType:WasmLocalRef, result:WasmLocalRef):Void {
		var pairs:Array<Array<IrType>> = [[I32, I64], [I64, I32], [I32, F64], [F64, I32], [I64, F64], [F64, I64]];
		for (pair in pairs) {
			var integers = !pair[0].match(F64) && !pair[1].match(F64);
			builder.localGet(leftType);
			builder.i32Const(module.runtimeTypeId(pair[0]));
			builder.emit(I32Eq);
			builder.localGet(rightType);
			builder.i32Const(module.runtimeTypeId(pair[1]));
			builder.emit(I32Eq);
			builder.emit(I32And);
			builder.if_(builder -> {
				for (side in [{box: left, type: pair[0]}, {box: right, type: pair[1]}]) {
					builder.localGet(side.box);
					for (instruction in numberPayload(side.type, integers))
						builder.emit(instruction);
				}
				builder.emit(integers ? I64Eq : F64Eq);
				builder.localSet(result);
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

	static function requiredStringOffset(strings:Map<String, Int>, value:String):Int {
		var offset = strings.get(value);
		if (offset == null)
			throw new InternalError('Missing Wasm string data for "$value"');
		return offset;
	}

	static function resultTypes(type:IrType):Array<WasmValueType>
		return (switch (type) {
			case Void: true;
			default: false;
		}) ? [] : [WasmModuleSupport.requireValueType(type)];
}

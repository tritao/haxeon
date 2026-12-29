package compiler.ffi.hxi;

import std.text.StringBuilder;
import compiler.core.InternalError;
import compiler.ffi.HaxeProjectionModel;
import compiler.ffi.hxi.HxiAbi.HxiAbiValue;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiDocumentation;
import compiler.ffi.hxi.HxiModel.HxiParameter;

/** Emits HXI callback types, Wasm/HL callback trampolines, entry wrappers, and error marshalling. */
class HxiCallbackEmitter {
	public static function emitCallbackErrorHelpers(output:StringBuilder, emitFunctions:Bool, emitTypes:Bool,
			hasCallbacks:Bool, callbackErrorType:String):Void {
		if (emitFunctions && hasCallbacks)
			output.append('function __hxi_callback_error_from_native(value:Int):$callbackErrorType return switch value { case 0 | 1 | 2 | 3 | 4 | 5: cast value; default: throw new std.Exception("Unknown native callback error kind"); };\n');
		if (emitTypes && hasCallbacks)
			output.append('enum $callbackErrorType:Int { None = 0; Exception = 1; WrongThread = 2; PointerContract = 3; AggregateContract = 4; StringContract = 5; }\n');
	}

	public static function emitCallbackTypes(output:StringBuilder, plan:HaxeProjectionModel,
			callbackDeclarations:Array<HxiDeclaration>, declarations:Map<String, HxiDeclaration>,
			aggregateDescriptors:Map<String, String>, callbackErrorType:String, callbackEntryModule:String):Void {
		var model = plan.source, abi = plan.abi, profile = plan.profile;
		for (callbackDeclaration in callbackDeclarations)
			switch callbackDeclaration {
				case Callback(name, parameters, result, callConvention, _):
					var projectedCallback = Lambda.find(plan.callbacks, callback -> callback.nativeName == name);
					if (projectedCallback == null)
						throw new InternalError('Missing projected callback "$name"');
					var projectedName = projectedCallback.name;
					var argumentTypes:Array<String> = [],
						codes:Array<String> = [],
						pointerSizes:Array<String> = [],
						pointerNullable:Array<String> = [],
						supported = true;
					for (parameter in parameters) {
						var classified = abi.classify(parameter.type),
							value = callbackProject(classified, profile);
						if (value == null) {
							supported = false;
							break;
						}
						argumentTypes.push('${parameter.name}:${value.haxeType}');
						codes.push(HxiCNativeEmitter.abiDescriptor(classified, declarations, abi,
							aggregateDescriptors));
						switch classified {
							case PointerValue(_, nullable, _, structure):
								var size = if (structure == null) 0 else switch declarations.get(structure) {
									case Structure(_, _, _): abi.structLayout(structure).size;
									case _: 0;
								};
								pointerSizes.push(Std.string(size));
								pointerNullable.push(nullable ? "1" : "0");
							case Utf8Value(nullable):
								pointerSizes.push("0");
								pointerNullable.push(nullable ? "1" : "0");
							case _:
								pointerSizes.push("0");
								pointerNullable.push("0");
						}
					}
					var classifiedResult = abi.classify(result, true),
						returnValue = HxiCNativeEmitter.project(classifiedResult, true, profile);
					if (!supported || returnValue == null)
						continue;
					var signature = HxiCNativeEmitter.callSignature(codes.join(",") + ">"
						+ HxiCNativeEmitter.abiDescriptor(classifiedResult, declarations, abi, aggregateDescriptors),
						callConvention);
					var nativeArguments:Array<String> = [], checks = false;
					for (parameter in parameters) {
						var classified = abi.classify(parameter.type),
							decoder = HxiCNativeEmitter.nativeEnumDecoder(classified, abi, profile);
						if (decoder == null) nativeArguments.push(parameter.name);
						else {
							checks = true;
							nativeArguments.push('$decoder(${parameter.name}.rawValue)');
						}
					}
					var registeredCallback = checks
						? '(function(${argumentTypes.join(", ")}):${returnValue.haxeType} { ${returnValue.haxeType == "Void" ? "" : "return "}callback(${nativeArguments.join(", ")}); })'
						: "callback";
					HxiNameValidator.emitDocumentation(output, model, name);
					var nativeEntry = nativeCallbackEntry(projectedName, name, parameters, result, abi, declarations,
						profile),
						userData = userDataIndex(parameters, declarations);
					var wasmEntry = callbackEntry(projectedName, name, parameters, result, abi, declarations,
						aggregateDescriptors, profile, nativeEntry == null ? -1 : userData);
					if (nativeEntry != null) {
						// The closure does not see `user_data`, which carries its id; it captures what it needs instead.
						var closureArguments =
							[for (index in 0...argumentTypes.length) if (index != userData) argumentTypes[index]];
						output.append('typedef $projectedName = (${closureArguments.join(", ")})->${returnValue.haxeType};\n');
						emitEntryCallback(output, model.name, projectedName, name, callbackErrorType,
							callbackEntryModule, wasmEntry == null ? null : wasmEntry.signature);
						continue;
					}
					output.append('typedef $projectedName = (${argumentTypes.join(", ")})->${returnValue.haxeType};\n');
					output.append('abstract ${projectedName}Callback(runtime.NativeHandle<"native_callback">) {\n');
					output.append('#if wasm\n');
					if (wasmEntry == null)
						output.append('\tpublic inline function new(callback:$projectedName) this = throw new std.Exception("HXI callback $name has arguments Wasm cannot pass");\n');
					else
						output.append('\tpublic inline function new(callback:$projectedName) this = runtime.wasm.Callbacks.create("$callbackEntryModule.__hxi_callback_entry_$name", "${wasmEntry.signature}", callback);\n');
					output.append('\tpublic inline function close():Bool return runtime.wasm.Callbacks.close(cast this);\n');
					output.append('\tpublic inline function errorKind():$callbackErrorType return ${model.name}.__hxi_callback_error_from_native(runtime.wasm.Callbacks.errorKind(cast this));\n');
					output.append('\tpublic inline function takeError():Null<std.bytes.Bytes> return runtime.wasm.Callbacks.takeError(cast this);\n');
					output.append('#else\n');
					output.append('\tpublic inline function new(callback:$projectedName) this = ${model.name}.__hxi_callback_create(std.bytes.Bytes.ofString("$signature"), std.bytes.Bytes.ofString("${pointerSizes.join(",")}"), std.bytes.Bytes.ofString("${pointerNullable.join(",")}"), $registeredCallback);\n');
					output.append('\tpublic inline function close():Bool return ${model.name}.__hxi_callback_close_$name(this);\n');
					output.append('\tpublic inline function errorKind():$callbackErrorType return ${model.name}.__hxi_callback_error_from_native(${model.name}.__hxi_callback_error_kind_$name(this));\n');
					output.append('\tpublic inline function takeError():Null<std.bytes.Bytes> return ${model.name}.__hxi_callback_take_error_$name(this);\n');
					output.append('#end\n');
					output.append('\tpublic static inline function fromNative(pointer:runtime.NativeHandle<"native_pointer">):${projectedName}Callback return cast ${model.name}.__hxi_callback_from_pointer_$name(std.bytes.Bytes.ofString("$signature"), std.bytes.Bytes.ofString("${pointerSizes.join(",")}"), std.bytes.Bytes.ofString("${pointerNullable.join(",")}"), pointer);\n');
					var callbackNames = [for (parameter in parameters) parameter.name],
						invokeArguments = callbackNames.length == 0 ? "" : ", " + callbackNames.join(", ");
					if (returnValue.haxeType == "Void")
						output.append('\tpublic inline function call(${argumentTypes.join(", ")}):Void { ${model.name}.__hxi_callback_invoke_$name(this$invokeArguments); }\n');
					else if (HxiCNativeEmitter.nativeEnumDecoder(classifiedResult, abi, profile) != null)
						output.append('\tpublic inline function call(${argumentTypes.join(", ")}):${returnValue.haxeType} return ${HxiCNativeEmitter.nativeEnumDecoder(classifiedResult, abi, profile)}(cast ${model.name}.__hxi_callback_invoke_$name(this$invokeArguments));\n');
					else
						output.append('\tpublic inline function call(${argumentTypes.join(", ")}):${returnValue.haxeType} return cast ${model.name}.__hxi_callback_invoke_$name(this$invokeArguments);\n');
					output.append('}\n');
				case _:
			}
	}

	public static function emitWasmCallbackEntries(output:StringBuilder, plan:HaxeProjectionModel,
			callbackDeclarations:Array<HxiDeclaration>, declarations:Map<String, HxiDeclaration>,
			aggregateDescriptors:Map<String, String>):Void {
		if (callbackDeclarations.length == 0)
			return;
		var abi = plan.abi, profile = plan.profile;
		output.append('#if wasm\n');
		output.append('@:hlNative("haxeon_runtime", "structFromLinear") extern function __hxi_struct_from_linear(pointer:Int, size:Int):std.bytes.Bytes;\n');
		output.append('@:hlNative("haxeon_runtime", "structToLinear") extern function __hxi_struct_to_linear(bytes:std.bytes.Bytes, pointer:Int, size:Int):Void;\n');
		output.append('@:hlNative("haxeon_runtime", "nativePointerFromAddress") extern function __hxi_native_pointer_from_address(address:Int):runtime.NativeHandle<"native_pointer">;\n');
		for (callbackDeclaration in callbackDeclarations)
			switch callbackDeclaration {
				case Callback(name, parameters, result, _, _):
					var projectedCallback = Lambda.find(plan.callbacks, callback -> callback.nativeName == name);
					var entry = projectedCallback == null ? null : callbackEntry(projectedCallback.name, name,
						parameters, result, abi, declarations, aggregateDescriptors, profile,
						nativeCallbackEntry(projectedCallback.name, name, parameters, result, abi, declarations,
						profile) == null ? -1 : userDataIndex(parameters, declarations));
					if (entry != null)
						output.append(entry.source);
				case _:
			}
		output.append('#end\n');
	}

	public static function emitNativeCallbackEntries(output:StringBuilder, plan:HaxeProjectionModel,
			callbackDeclarations:Array<HxiDeclaration>, declarations:Map<String, HxiDeclaration>):Void {
		var abi = plan.abi, profile = plan.profile, entries:Array<String> = [];
		for (callbackDeclaration in callbackDeclarations)
			switch callbackDeclaration {
				case Callback(name, parameters, result, _, _):
					var projectedCallback = Lambda.find(plan.callbacks, callback -> callback.nativeName == name);
					if (projectedCallback == null)
						continue;
					var entry = nativeCallbackEntry(projectedCallback.name, name, parameters, result, abi,
						declarations, profile);
					if (entry == null)
						continue;
					entries.push('final __hxi_callbacks_$name = new runtime.native.CallbackTable<${projectedCallback.name}>();\n');
					entries.push('final __hxi_callback_pointer_$name:runtime.memory.RawPtr<Dynamic> = __hxi_native_function_pointer(__hxi_callback_entry_$name);\n');
					entries.push(entry);
				case _:
			}
		if (entries.length != 0) {
			output.append('#if wasm\n');
			output.append('@:hlNative("haxeon_runtime", "nativeCallbackPointer") extern function __hxi_callback_pointer(callback:runtime.NativeHandle<"native_callback">):runtime.memory.RawPtr<Dynamic>;\n');
			output.append('#else\n');
			output.append('@:hlNative("haxeon_runtime", "nativeFunctionPointer") extern function __hxi_native_function_pointer(entry:Dynamic):runtime.memory.RawPtr<Dynamic>;\n');
			output.append('@:hlNative("haxeon_runtime", "wordPointer") extern function __hxi_word_pointer(value:Int):runtime.memory.RawPtr<Dynamic>;\n');
			output.append('@:hlNative("haxeon_runtime", "pointerWord") extern function __hxi_pointer_word(pointer:runtime.memory.RawPtr<Dynamic>):Int;\n');
			output.append('@:hlNative("haxeon_runtime", "callbackEnter") extern function __hxi_callback_enter(owner:runtime.memory.RawPtr<Dynamic>):Int;\n');
			output.append('@:hlNative("haxeon_runtime", "callbackLeave") extern function __hxi_callback_leave(levels:Int):Void;\n');
			for (entry in entries)
				output.append(entry);
			output.append('#end\n');
		}
	}

	public static function emitCallbackExterns(output:StringBuilder, plan:HaxeProjectionModel,
			callbackDeclarations:Array<HxiDeclaration>, declarations:Map<String, HxiDeclaration>):Void {
		var abi = plan.abi, profile = plan.profile;
		for (callbackDeclaration in callbackDeclarations)
			switch callbackDeclaration {
				case Callback(name, parameters, result, _, _):
					var projectedCallback = Lambda.find(plan.callbacks, callback -> callback.nativeName == name);
					if (projectedCallback != null
						&& nativeCallbackEntry(projectedCallback.name, name, parameters, result, abi, declarations,
						profile) == null) {
						output.append('@:hlNative("haxeon_runtime", "native_callback_close") extern function __hxi_callback_close_$name(callback:runtime.NativeHandle<"native_callback">):Bool;\n');
						output.append('@:hlNative("haxeon_runtime", "native_callback_from_pointer") extern function __hxi_callback_from_pointer_$name(signature:std.bytes.Bytes, pointerSizes:std.bytes.Bytes, pointerNullable:std.bytes.Bytes, pointer:runtime.NativeHandle<"native_pointer">):runtime.NativeHandle<"native_callback">;\n');
						var invokeParameters = [for (index in 0...parameters.length) 'arg$index:Dynamic'];
						output.append('@:hlNative("haxeon_runtime", "native_callback_invoke_${parameters.length}") extern function __hxi_callback_invoke_$name(callback:runtime.NativeHandle<"native_callback">${invokeParameters.length == 0 ? "" : ", " + invokeParameters.join(", ")}):Dynamic;\n');
						output.append('@:hlNative("haxeon_runtime", "native_callback_error_kind") extern function __hxi_callback_error_kind_$name(callback:runtime.NativeHandle<"native_callback">):Int;\n');
						output.append('@:hlNative("haxeon_runtime", "native_callback_take_error") extern function __hxi_callback_take_error_$name(callback:runtime.NativeHandle<"native_callback">):Null<std.bytes.Bytes>;\n');
					}
				case _:
			}
	}

	public static function emitCallbackCreateExtern(output:StringBuilder):Void
		output.append('@:hlNative("haxeon_runtime", "native_callback_create") extern function __hxi_callback_create(signature:std.bytes.Bytes, pointerSizes:std.bytes.Bytes, pointerNullable:std.bytes.Bytes, callback:Dynamic):runtime.NativeHandle<"native_callback">;\n');

	public static function callbackResultType(value:HxiAbiValue, profile:Null<HxiProjectionProfile>):Null<{
		name:String,
		nullable:Bool
	}>
		return switch value {
			case CallbackValue(name, _, _, nullable): {
				name: HxiNameValidator.projectedTypeName(name, profile) + "Callback",
				nullable: nullable
			};
			case _: null;
		};

	public static function emitCallbackResultWrapper(output:StringBuilder, publicName:String, rawName:String,
			argumentTypes:Array<String>, callbackType:String,
			nullable:Bool, documentation:Null<HxiDocumentation>):Void {
		var arguments = [for (index in 0...argumentTypes.length) 'arg$index:${argumentTypes[index]}'],
			callArguments = [for (index in 0...argumentTypes.length) 'arg$index'];
		HxiNameValidator.emitDocumentationValue(output, documentation);
		var resultType = nullable ? 'Null<$callbackType>' : callbackType,
			conversion = nullable ? '__pointer == null ? null : $callbackType.fromNative(__pointer)'
				: '$callbackType.fromNative(__pointer)';
		output.append('function $publicName(${arguments.join(", ")}):$resultType { var __pointer = $rawName(${callArguments.join(", ")}); return $conversion; }\n');
	}

	/**
	 * The Wasm entry function for one callback type and the Wasm32 C signature native code calls it with.
	 *
	 * The host's function-table entry calls it with the closure's id followed by the C arguments as the Wasm32 C
	 * ABI passes them: scalars as they are, a record holding one scalar as that scalar, other records and structure
	 * pointers as linear addresses, and a record result through a leading address. It converts those to the
	 * callback's Haxe arguments, calls the closure, and records an exception instead of letting it unwind through
	 * native frames. It returns null for callback shapes it cannot convert. The function lives in the functions
	 * module, so it calls that module's helpers unqualified.
	 */
	static function callbackEntry(projectedName:String, name:String, parameters:Array<HxiParameter>,
			result:compiler.ffi.hxi.HxiModel.HxiType, abi:HxiAbi,
			declarations:Map<String, HxiDeclaration>, aggregateDescriptors:Map<String, String>,
			?profile:HxiProjectionProfile, userData:Int = -1):Null<{
				source:String,
				signature:String
			}> {
		// The signature is the C function native code calls; the host adds the id when it forwards the call.
		var rawParameters = ["id:Int"],
			letters:Array<String> = [],
			values:Array<String> = [],
			statements:Array<String> = [];
		function recordName(structure:String):String
			return HxiNameValidator.projectedTypeReferenceName(HxiNameValidator.projectedTypeName(structure, profile),
				profile);
		function structureSize(structure:String):Null<Int>
			return switch declarations.get(structure) {
				case Structure(_, _, _): abi.structLayout(structure).size;
				case _: null;
			};
		for (index in 0...parameters.length) {
			var classified = abi.classify(parameters[index].type),
				argument = 'arg$index';
			if (index == userData) {
				// The closure does not take `user_data` (`nativeCallbackEntry`); the host's table entry carries its id.
				rawParameters.push('$argument:Int');
				letters.push("i");
				continue;
			}
			switch classified {
				case PointerValue(_, nullable, _, structure) if (structure != null):
					var size = structureSize(structure);
					if (size == null)
						return null;
					rawParameters.push('$argument:Int');
					letters.push("i");
					if (nullable)
						values.push('($argument == 0 ? null : ${recordName(structure)}.__hxi_attach(__hxi_struct_from_linear($argument, $size)))');
					else {
						statements.push('if ($argument == 0) throw new std.Exception("HXI callback received null for non-nullable pointer");');
						values.push('${recordName(structure)}.__hxi_attach(__hxi_struct_from_linear($argument, $size))');
					}
				case PointerValue(_, _, _, _):
					var projected = callbackProject(classified, profile);
					if (projected == null)
						return null;
					rawParameters.push('$argument:Int');
					letters.push("i");
					statements.push('var __pointer$index:${projected.haxeType} = cast __hxi_native_pointer_from_address($argument);');
					values.push('__pointer$index');
				case AggregateValue(structure, size, alignment):
					var single = singleScalarCode(HxiCNativeEmitter.aggregateDescriptor(structure, size, alignment,
						declarations, abi, aggregateDescriptors));
					if (single == null) {
						rawParameters.push('$argument:Int');
						letters.push("i");
						values.push('${recordName(structure)}.__hxi_attach(__hxi_struct_from_linear($argument, $size))');
					} else {
						var scalar = scalarAccess(single);
						if (scalar == null)
							return null;
						rawParameters.push('$argument:${scalar.type}');
						letters.push(scalar.letter);
						statements.push('var __record$index = std.bytes.Bytes.alloc($size); __record$index.${scalar.set}(0, $argument);');
						values.push('${recordName(structure)}.__hxi_attach(__record$index)');
					}
				case Utf8Value(_) | CallbackValue(_, _, _, _):
					return null;
				case _:
					var projected = callbackProject(classified, profile),
						letter = scalarLetter(HxiCNativeEmitter.abiDescriptor(classified, declarations, abi,
							aggregateDescriptors));
					if (projected == null || letter == null)
						return null;
					rawParameters.push('$argument:${projected.haxeType}');
					letters.push(letter);
					var decoder = HxiCNativeEmitter.nativeEnumDecoder(classified, abi, profile);
					values.push(decoder == null ? argument : '$decoder($argument.rawValue)');
			}
		}
		var call = '__callback(${values.join(", ")})',
			resultLetter:String,
			returnType:String,
			body:String,
			fallback = "";
		switch abi.classify(result, true) {
			case VoidValue:
				resultLetter = "v";
				returnType = "Void";
				body = '$call;';
			case AggregateValue(structure, size, alignment):
				var single = singleScalarCode(HxiCNativeEmitter.aggregateDescriptor(structure, size, alignment,
					declarations, abi, aggregateDescriptors));
				if (single == null) {
					rawParameters.insert(1, '__result:Int');
					letters.insert(0, "i");
					resultLetter = "v";
					returnType = "Void";
					body = '__hxi_struct_to_linear(cast $call, __result, $size);';
				} else {
					var scalar = scalarAccess(single);
					if (scalar == null)
						return null;
					resultLetter = scalar.letter;
					returnType = scalar.type;
					body = 'var __bytes:std.bytes.Bytes = cast $call; return __bytes.${scalar.get}(0);';
					fallback = ' return ${scalar.zero};';
				}
			case PointerValue(_, _, _, _) | Utf8Value(_) | CallbackValue(_, _, _, _):
				return null;
			case classifiedResult:
				var projected = HxiCNativeEmitter.project(classifiedResult, true, profile),
					letter = scalarLetter(HxiCNativeEmitter.abiDescriptor(classifiedResult, declarations, abi,
						aggregateDescriptors));
				if (projected == null || letter == null)
					return null;
				resultLetter = letter;
				returnType = projected.haxeType;
				body = 'return $call;';
				fallback = ' return cast 0;';
		}
		statements.unshift('var __callback:$projectedName = cast runtime.wasm.Callbacks.closure(id);');
		return {
			source: '@:expose function __hxi_callback_entry_$name(${rawParameters.join(", ")}):$returnType { try { ${statements.join(" ")} $body } catch (error:std.Exception) runtime.wasm.Callbacks.fail(id, error);$fallback }\n',
			signature: resultLetter + letters.join("")
		};
	}

	/**
	 * The handle of a callback type native code calls through its entry function (ADR 0017, decision 5). On the VM and HL/C
	 * it is the closure's id in the type's `CallbackTable`, and a function taking it passes the entry and the id as
	 * `user_data`; on Wasm the host makes a table entry bound to the closure, and `user_data` is unused.
	 */
	static function emitEntryCallback(output:StringBuilder, module:String, projectedName:String, name:String,
			callbackErrorType:String, entryModule:String, wasmSignature:Null<String>):Void {
		var handle = '${projectedName}Callback';
		output.append('#if wasm\n');
		output.append('abstract $handle(runtime.NativeHandle<"native_callback">) {\n');
		if (wasmSignature == null)
			output.append('\tpublic inline function new(callback:$projectedName) this = throw new std.Exception("HXI callback $name has arguments Wasm cannot pass");\n');
		else
			output.append('\tpublic inline function new(callback:$projectedName) this = runtime.wasm.Callbacks.create("$entryModule.__hxi_callback_entry_$name", "$wasmSignature", callback);\n');
		output.append('\tpublic inline function close():Bool return runtime.wasm.Callbacks.close(cast this);\n');
		output.append('\tpublic inline function errorKind():$callbackErrorType return $module.__hxi_callback_error_from_native(runtime.wasm.Callbacks.errorKind(cast this));\n');
		output.append('\tpublic inline function takeError():Null<std.bytes.Bytes> return runtime.wasm.Callbacks.takeError(cast this);\n');
		output.append('\t/** The function pointer native code calls. */\n');
		output.append('\tpublic inline function functionPointer():runtime.memory.RawPtr<Dynamic> return $module.__hxi_callback_pointer(this);\n');
		output.append('\t/** The `user_data` native code passes back, which the host\'s table entry does not need. */\n');
		output.append('\tpublic inline function userData():runtime.memory.RawPtr<Dynamic> return cast null;\n');
		output.append('}\n');
		output.append('#else\n');
		output.append('abstract $handle(Int) {\n');
		output.append('\tpublic inline function new(callback:$projectedName) this = $module.__hxi_callbacks_$name.add(callback);\n');
		output.append('\tpublic inline function close():Bool return $module.__hxi_callbacks_$name.remove(this);\n');
		output.append('\tpublic inline function errorKind():$callbackErrorType return $module.__hxi_callback_error_from_native($module.__hxi_callbacks_$name.errorKind(this));\n');
		output.append('\tpublic inline function takeError():Null<std.bytes.Bytes> return $module.__hxi_callbacks_$name.takeError(this);\n');
		output.append('\t/** The function pointer native code calls: the type\'s entry function. */\n');
		output.append('\tpublic inline function functionPointer():runtime.memory.RawPtr<Dynamic> return $module.__hxi_callback_pointer_$name;\n');
		output.append('\t/** The `user_data` native code passes back: the closure\'s id. */\n');
		output.append('\tpublic inline function userData():runtime.memory.RawPtr<Dynamic> return $module.__hxi_word_pointer(this);\n');
		output.append('}\n');
		output.append('#end\n');
	}

	/**
	 * The callback parameter of a function taking one native code calls through its entry function, and the function's
	 * `user_data` that carries the closure's id (ADR 0017, decision 5); null for any other function.
	 */
	public static function entryCallbackPair(parameters:Array<HxiParameter>, arguments:Array<HxiAbiValue>, abi:HxiAbi,
			declarations:Map<String, HxiDeclaration>, profile:Null<HxiProjectionProfile>):Null<{
				callback:Int,
				userData:Int
			}> {
		var callback = -1;
		for (index in 0...arguments.length)
			switch arguments[index] {
				case CallbackValue(name, _, _, _):
					if (callback >= 0)
						return null;
					switch declarations.get(name) {
						case Callback(_, callbackParameters, callbackResult, _, _):
							if (nativeCallbackEntry("", name, callbackParameters, callbackResult, abi, declarations,
								profile) == null)
								return null;
						case _:
							return null;
					}
					callback = index;
				case _:
			}
		var userData = userDataIndex(parameters, declarations);
		return callback < 0 || userData < 0 ? null : {callback: callback, userData: userData};
	}

	/** The index of a callback type's `user_data`: its one void pointer parameter, or -1 when it has none or several. */
	static function userDataIndex(parameters:Array<HxiParameter>, declarations:Map<String, HxiDeclaration>):Int {
		var found = -1;
		for (index in 0...parameters.length)
			if (HxiValidator.voidPointer(parameters[index].type, declarations)) {
				if (found >= 0)
					return -1;
				found = index;
			}
		return found;
	}

	/**
	 * The entry function native code calls on the VM and HL/C for one callback type (ADR 0017, decision 5), or null when
	 * the type keeps the runtime's callback bridge. Its parameters are the callback's C parameters; `user_data` carries the
	 * closure's id in the type's `CallbackTable`. It takes scalars, handles and enums besides `user_data`, few enough to
	 * travel in registers on every ABI, since the VM calls it with the C convention its JIT uses for register arguments.
	 * Narrow integers are read by their low bits only, as C leaves the rest of the register unspecified. The entry checks
	 * the thread, leaves the collector's blocking mode for the call, and records an exception instead of letting it unwind
	 * through native frames.
	 */
	static function nativeCallbackEntry(projectedName:String, name:String, parameters:Array<HxiParameter>,
			result:compiler.ffi.hxi.HxiModel.HxiType, abi:HxiAbi, declarations:Map<String, HxiDeclaration>,
			?profile:HxiProjectionProfile):Null<String> {
		var userData = userDataIndex(parameters, declarations);
		if (userData < 0)
			return null;
		var rawParameters:Array<String> = [],
			values:Array<String> = [],
			integerRegisters = 0,
			floatRegisters = 0;
		for (index in 0...parameters.length) {
			var argument = 'arg$index';
			if (index == userData) {
				rawParameters.push('$argument:runtime.memory.RawPtr<Dynamic>');
				integerRegisters++;
				continue;
			}
			var classified = abi.classify(parameters[index].type);
			switch classified {
				case IntegerValue(64, _) | EnumerationValue(_, 64, _):
					rawParameters.push('$argument:Int64');
					values.push(HxiCNativeEmitter.nativeIntegerRead(classified, argument, abi, profile));
					integerRegisters++;
				case IntegerValue(bits, sign) | EnumerationValue(_, bits, sign) if (bits <= 32):
					rawParameters.push('$argument:Int');
					var value = bits == 32 ? argument : sign == Unsigned || sign == PlainChar
						? '($argument & ${(1 << bits) - 1})' : '(($argument << ${32 - bits}) >> ${32 - bits})';
					values.push(HxiCNativeEmitter.nativeIntegerRead(classified, value, abi, profile));
					integerRegisters++;
				case HandleValue(_):
					var projected = HxiCNativeEmitter.project(classified, false, profile);
					if (projected == null)
						return null;
					rawParameters.push('$argument:${projected.haxeType}');
					values.push(argument);
					integerRegisters++;
				case Boolean32Value:
					rawParameters.push('$argument:Int');
					values.push('$argument != 0');
					integerRegisters++;
				case FloatValue(64):
					rawParameters.push('$argument:Float');
					values.push(argument);
					floatRegisters++;
				case _:
					return null;
			}
		}
		if (integerRegisters > 8 || floatRegisters > 8)
			return null;
		var classifiedResult = abi.classify(result, true);
		var projectedResult = HxiCNativeEmitter.project(classifiedResult, true, profile);
		var fallback:Null<String> = switch classifiedResult {
			case VoidValue: "";
			case IntegerValue(64, _): "0";
			case IntegerValue(bits, _) if (bits <= 32): "0";
			case FloatValue(64): "0.0";
			case HandleValue(_): "cast 0";
			case _: null;
		};
		if (fallback == null || projectedResult == null)
			return null;
		var returnType = projectedResult.haxeType;
		var call = '__callback(${values.join(", ")})',
			returns = returnType != "Void",
			table = '__hxi_callbacks_$name';
		return 'function __hxi_callback_entry_$name(${rawParameters.join(", ")}):$returnType {'
			+ ' var __id = __hxi_pointer_word(arg$userData);'
			+ ' var __levels = __hxi_callback_enter($table.thread(__id));'
			+ ' if (__levels < 0) { $table.calledOnWrongThread(__id); return${returns ? " " + fallback : ""}; }'
			+ (returns ? ' var __result:$returnType = $fallback;' : "")
			+ ' try { var __callback:Null<$projectedName> = $table.closure(__id); if (__callback != null) ${returns ? "__result = " : ""}$call; }'
			+ ' catch (error:std.Exception) $table.fail(__id, error);'
			+ ' __hxi_callback_leave(__levels);'
			+ (returns ? ' return __result;' : "")
			+ ' }\n';
	}

	/** The element code of a record descriptor `{size;align;elements}` with exactly one element. */
	static function singleScalarCode(descriptor:String):Null<String> {
		if (!StringTools.startsWith(descriptor, "{") || !StringTools.endsWith(descriptor, "}"))
			return null;
		var parts = descriptor.removePrefix("{").removeSuffix("}").split(";");
		return parts.length == 3 && !parts[2].contains(",") && !parts[2].contains("{") ? parts[2] : null;
	}

	/** The Wasm value letter a scalar descriptor code travels as in the Wasm32 C ABI. */
	static function scalarLetter(code:String):Null<String>
		return switch code {
			case "1" | "2" | "3" | "4" | "5" | "6" | "11" | "13" | "14": "i";
			case "7" | "8": "j";
			case "9": "f";
			case "10": "d";
			case _: null;
		};

	/** The Haxe type, Wasm letter, zero and haxe.io.Bytes accessors for a record's single scalar element. */
	static function scalarAccess(code:String):Null<{
		type:String,
		letter:String,
		zero:String,
		get:String,
		set:String
	}>
		return switch code {
			case "2": {
				type: "Int",
				letter: "i",
				zero: "0",
				get: "get",
				set: "set"
			};
			case "4": {
				type: "Int",
				letter: "i",
				zero: "0",
				get: "getUInt16",
				set: "setUInt16"
			};
			case "5" | "6": {
				type: "Int",
				letter: "i",
				zero: "0",
				get: "getInt32",
				set: "setInt32"
			};
			case "7" | "8": {
				type: "Int64",
				letter: "j",
				zero: "0",
				get: "getInt64",
				set: "setInt64"
			};
			case "9": {
				type: "Float",
				letter: "f",
				zero: "0.0",
				get: "getFloat",
				set: "setFloat"
			};
			case "10": {
				type: "Float",
				letter: "d",
				zero: "0.0",
				get: "getDouble",
				set: "setDouble"
			};
			case _: null;
		};

	static function callbackProject(value:HxiAbiValue, ?profile:HxiProjectionProfile):Null<{
		haxeType:String,
		code:Int,
		nativePointer:Bool,
		nullable:Bool
	}>
		return switch value {
			case PointerValue(_, nullable, opaquePointee, structure): {
				haxeType: opaquePointee != null ? HxiNameValidator.projectedTypeReferenceName(nullable
					? 'Null<${HxiNameValidator.projectedTypeName(opaquePointee, profile)}>'
					: HxiNameValidator.projectedTypeName(opaquePointee, profile),
					profile) : structure == null ? (nullable ? 'Null<runtime.NativeHandle<"native_pointer">>'
					: 'runtime.NativeHandle<"native_pointer">') : HxiNameValidator.projectedTypeReferenceName(nullable
					? 'Null<${HxiNameValidator.projectedTypeName(structure, profile)}>'
					: HxiNameValidator.projectedTypeName(structure, profile), profile),
				code: 11,
				nativePointer: opaquePointee != null || structure == null,
				nullable: nullable
			};
			case _: HxiCNativeEmitter.project(value, false, profile);
		};
}

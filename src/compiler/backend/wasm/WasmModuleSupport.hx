package compiler.backend.wasm;

import std.text.StringBuilder;
import compiler.core.Symbol.SymbolTable;
import compiler.core.InternalError;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.analysis.IrReachability;
import compiler.ir.analysis.IrEnumEscapeReach;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrCNative;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrRetention;
import std.bytes.Bytes as HaxeBytes;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModule.WasmDataSegment;
import compiler.backend.wasm.runtime.WasmCAbi;
import compiler.backend.wasm.runtime.WasmBuiltinRuntime;
import compiler.backend.wasm.runtime.WasmScalarAbi;

typedef WasmClosureTypes = {
	final staticType:Int;
	var instanceType:Null<Int>;
}

/** Reachable IR usage shared by the linear-memory and Wasm GC module builders. */
typedef WasmProgramUsage = {
	final usedGlobals:compiler.core.Symbol.SymbolMap<Bool>;
	final constructedObjects:Map<String, Bool>;
	final constructedEnums:Map<String, Bool>;
	final constStrings:Array<String>;
	final usesLinearMemory:Bool;
	final usesStaticData:Bool;
}

class WasmModuleSupport {
	/**
	 * The host natives that name an exception's stack (haxe.CallStack on Wasm): imports from "haxeon_host" with
	 * `CompileOptions.wasmHostStacks`, functions giving 0 bytes without it.
	 */
	public static inline final HOST_STACK_CAPTURE = "stack_capture";

	public static inline final HOST_STACK_BYTE = "stack_byte";

	/** The runtime native of `runtime.IdentityHash.of`: an object's identity hash. */
	public static inline final IDENTITY_HASH = "__identity_hash";

	/**
	 * Whether the target layer checks the IR its own rewrites make (`IrVerifier`). Development builds and `--check-reuse` do; a
	 * release build does not, as with the final IR (`CompileOptions.verifyIr`), since it verifies the whole program again on
	 * every build and the module is validated anyway (`WasmValidator`).
	 */
	public static function checksTargetIr(options:compiler.backend.Backend.BackendOptions):Bool
		return options.developmentMetadata != false || options.checkReuse == true;

	/**
	 * Mixes the `I32` in `local` (an address, or a counter's value) into an identity hash, left on the stack: murmur3's
	 * finalizer, which maps 0 to 0 and every other value to a different nonzero one.
	 */
	public static function mixIdentityHash(local:Int):Array<WasmInstruction> {
		// Each step xors the value with its high bits shifted down, then multiplies; the last only xors.
		var mixed:Array<WasmInstruction> = [LocalGet(local)];
		for (step in [{shift: 16, multiplier: -2048144789}, {shift: 13, multiplier: -1028477387}])
			mixed = mixed.concat([
				LocalGet(local),
				I32Const(step.shift),
				I32ShrU,
				I32Xor,
				I32Const(step.multiplier),
				I32Mul,
				LocalTee(local)
			]);
		return mixed.concat([LocalGet(local), I32Const(16), I32ShrU, I32Xor]);
	}

	public static function enumCaseKey(name:String, constructor:Int):String
		return "$enum-case:" + name.byteLength() + ":" + name + ":" + constructor;

	/**
	 * Whether `object` is a compiler-internal synthetic helper class (`$cell:`, `$lambda-env:`, value/enum/scalar
	 * wrappers; not the frame of an async function, which extends a class) whose name does not need to be embedded in `Data` for `Std.string` or dynamic-array diagnostics.
	 */
	public static function isSyntheticRuntimeObject(object:IrObject):Bool {
		if (object.boxedValue != null || object.inlineEnum != null || object.optionalComponents != null
			|| object.nullableResult != null)
			return true;
		var name = object.name;
		return object.base == null && compiler.semantic.LambdaName.isCapture(name)
			|| name.startsWith("$value-interface-box:")
			|| name.startsWith("$optional-scalar:")
			|| name.startsWith("$nullable-scalar:")
			|| name.startsWith("$inline-enum:");
	}

	/** Runtime display name for `name`, collapsing `$generic:$owner:Owner[...]<...>` specializations to `Owner`. */
	public static inline function runtimeClassName(name:String):String {
		var owner = compiler.semantic.GeneratedNames.ownerSpecializationDeclaration(name);
		return owner != null ? owner : name;
	}

	/** Scans reachable functions once for used globals, constructed objects/enums, string literals, and linear-memory ops. */
	public static function collectProgramUsage(program:IrProgram,
			reachable:compiler.core.Symbol.SymbolMap<Bool>):WasmProgramUsage {
		var usedGlobals = new compiler.core.Symbol.SymbolMap<Bool>(),
			constructedObjects:Map<String, Bool> = [],
			constructedEnums:Map<String, Bool> = [],
			seenStrings:Map<String, Bool> = [],
			constStrings:Array<String> = [],
			usesLinearMemory = false,
			usesStaticData = false;
		for (fn in program.functions) {
			if (!reachable.exists(fn.symbol.symbolId()))
				continue;
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.ConstString:
						var value = body.string(row);
						if (!seenStrings.exists(value)) {
							seenStrings.set(value, true);
							constStrings.push(value);
						}
					case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.CNativeCall:
						var out = body.output(row);
						if (out.exists())
							switch IrTypeTools.valueType(body.valueType(out)) {
								case Obj(nameSym): var name = nameSym.name();
									constructedObjects.set(name, true);
								default:
							}
					case IrOpcode.MakeEnum:
						var out = body.output(row);
						if (out.exists())
							switch IrTypeTools.valueType(body.valueType(out)) {
								case Enum(nameSym): var name = nameSym.name();
									constructedEnums.set(name, true);
								default:
							}
					case IrOpcode.GlobalGet, IrOpcode.GlobalSet:
						usedGlobals.set(body.symbol(row).symbolId(), true);
					case IrOpcode.MemoryLoad, IrOpcode.MemoryStore, IrOpcode.SpanGet:
						usesLinearMemory = true;
					case IrOpcode.StaticDataAddress:
						usesStaticData = true;
					default:
				}
		}
		return {
			usedGlobals: usedGlobals,
			constructedObjects: constructedObjects,
			constructedEnums: constructedEnums,
			constStrings: constStrings,
			usesLinearMemory: usesLinearMemory,
			usesStaticData: usesStaticData
		};
	}

	/** Enum values that can escape from already-reached code or enter through a host boundary.
	 * Dynamic stringification is an any-subject operation, so any such value may reach it.
	 */
	public static function stringifiableEnums(program:IrProgram,
			reachable:compiler.core.Symbol.SymbolMap<Bool>, ?knownUsedNatives:Map<String, Bool>):Map<String, Bool> {
		var roots:Array<Int> = [],
			result:Map<String, Bool> = [],
			arbitraryDynamic = false;
		function hasDynamic(type:IrType):Bool
			return switch type {
				case Dyn: true;
				case Array(element), Iterator(element), Nullable(element): hasDynamic(element);
				case Function(arguments, result): arguments.any(hasDynamic) || hasDynamic(result);
				default: false;
			};
		function boundary(type:IrType):Void {
			if (hasDynamic(type))
				arbitraryDynamic = true;
			IrEnumEscapeReach.addNativeRoot(roots, type);
		}
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var sourceFunction = switch fn.kind {
					case Ordinary, GenericSpecialization(_), SourceLambda: true;
					default: false;
				};
				if (fn.retention != Reachable && sourceFunction) {
					for (argument in fn.arguments)
						boundary(argument.type);
					boundary(fn.result);
				}
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.ToDyn)
						roots.push(body.valueTypeId(body.operand(row, 0)));
			}
		var used = knownUsedNatives != null ? knownUsedNatives : IrReachability.natives(program, reachable);
		for (native in program.natives)
			if (used.exists(native.name) && native.library != "haxeon_runtime") {
				boundary(native.result);
				for (argument in native.arguments)
					switch argument {
						case Function(_, _):
							boundary(argument);
						default:
					}
			}
		for (native in program.cNatives)
			if (used.exists(native.name)) {
				boundary(native.result);
				for (argument in native.arguments)
					switch argument {
						case Function(_, _):
							boundary(argument);
						default:
					}
			}
		if (arbitraryDynamic)
			for (entry in program.enums)
				result.set(entry.name, true);
		for (name in new IrEnumEscapeReach(program).collect(roots, _ -> false).keys())
			result.set(name, true);
		return result;
	}

	/** Linear GC needs every cached enum root before its collector is generated. */
	public static function nullaryEnumKeys(program:IrProgram,
			reachable:compiler.core.Symbol.SymbolMap<Bool>):Array<String> {
		var used:Map<String, Bool> = [];
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.MakeEnum && body.operandCount(row) == 0
						&& body.valueType(body.output(row)).match(Enum(_)))
						used.set(enumCaseKey(body.symbol(row).name, body.auxInt(row, 1)), true);
			}
		var result:Array<String> = [for (key in used.keys()) key];
		result.sort((left, right) -> std.Comparison.compare(left, right));
		return result;
	}

	public static function addMemoryStatExport(module:WasmModule, name:String, body:Array<WasmInstruction>):Void {
		var index = module.addFunction(new WasmFunction(name, {parameters: [], results: [I32]}, [], body));
		module.exports.push({name: name, functionIndex: index});
	}

	public static function addCNativeImports(module:WasmModule, functions:Map<String, Int>, program:IrProgram,
			used:compiler.core.Symbol.SymbolMap<Bool>):Void {
		for (native in program.cNatives) {
			var id = compiler.core.Symbol.SymbolTable.known(native.name);
			if (id.isNone() || !used.exists(id) || WasmBuiltinRuntime.isBuiltinLibrary(native.library))
				continue;
			var type:WasmFunctionType = WasmCAbi.of(native)
				.importType([for (argument in native.arguments) requireValueType(argument)],
				resultTypes(native.result));
			var importModule = native.library == null || native.library == "" ? "env" : native.library,
				importName = native.symbol;
			functions.set(native.name, module.addImport(importModule, importName, type));
		}
	}

	/**
	 * The HaxeonHost C function a runtime native calls on Wasm (see stdlib/haxeon/wasm/HaxeonHost.hxi), so a host
	 * never reads how a backend lays out Haxe values: `trace` prints through HaxeonHost.print.
	 */
	public static function hostCNative(program:IrProgram, nativeName:String):Null<IrCNative> {
		// Worked out once per program and kept on it.
		var hostCNatives = program.hostCNatives;
		if (hostCNatives == null) {
			hostCNatives = [];
			program.hostCNatives = hostCNatives;
			var hosted:Map<String, IrCNative> = [];
			for (native in program.cNatives)
				if (native.library == "haxeon_host")
					hosted.set(native.symbol, native);
			for (native in program.natives) {
				var host = switch native.symbol {
					case "__sys_print": hosted.get("print");
					case _: null;
				};
				if (host != null)
					hostCNatives.set(native.name, host);
			}
		}
		return hostCNatives.get(nativeName);
	}

	/** The requested exports followed by every function declared `@:expose`, which the host calls by name. */
	public static function exportedFunctions(program:IrProgram, requested:Array<String>):Array<String> {
		var result = requested.copy();
		for (fn in program.functions)
			if (fn.retention == Expose && result.indexOf(fn.name) < 0)
				result.push(fn.name);
		return result;
	}

	public static function reachableCNatives(program:IrProgram,
			reachable:compiler.core.Symbol.SymbolMap<Bool>):compiler.core.Symbol.SymbolMap<Bool> {
		var result = new compiler.core.Symbol.SymbolMap<Bool>();
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var body = fn.encodedBody();
				for (row in body.rows())
					switch body.opcode(row) {
						case IrOpcode.CNativeCall:
							result.set(body.symbol(row).symbolId(), true);
						case IrOpcode.Call:
							var host = hostCNative(program, body.symbol(row).name);
							if (host != null)
								result.set(compiler.core.Symbol.SymbolTable.intern(host.name), true);
						default:
					}
			}
		return result;
	}

	public static function memoryPages(bytes:Int):Int
		return Math.trunc(Math.ceil(bytes / 65536.0));

	/**
	 * Place static data in linear memory as active data segments starting at `start`, with the classes' hashes
	 * (`WasmModule.classHashTable`).
	 */
	public static function placeStaticData(program:IrProgram, module:WasmModule, start:Int,
			reachable:compiler.core.Symbol.SymbolMap<Bool>):{
				addresses:Map<String, Int>,
				end:Int
			} {
		var layout = layoutStaticData(program, start, reachable, module);
		for (segment in layout.segments)
			module.data.push(segment);
		return {addresses: layout.addresses, end: layout.end};
	}

	/**
	 * Assign each distinct static data blob an 8-byte-aligned address from `start`, then the classes' stable hashes of `module`'s
	 * type ids, whose address becomes its `classHashTable`, and their subtree ends (`classSubtreeEnds`) when the ids number the tree.
	 */
	public static function layoutStaticData(program:IrProgram, start:Int,
			reachable:compiler.core.Symbol.SymbolMap<Bool>,
			module:WasmModule):{
				addresses:Map<String, Int>,
				segments:Array<WasmDataSegment>,
				end:Int
			} {
		var addresses:Map<String, Int> = [], segments:Array<WasmDataSegment> = [], next = start;
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var body = fn.encodedBody();
				for (row in body.rows())
					switch body.opcode(row) {
						case IrOpcode.StaticDataAddress:
							var bytes = [for (index in 1...body.runLength(row)) body.auxInt(row, index)],
								key = staticDataKey(bytes);
							if (!addresses.exists(key)) {
								var offset = align(next, 8),
									data = HaxeBytes.alloc(bytes.length);
								for (index in 0...bytes.length)
									data.set(index, bytes[index]);
								segments.push({offset: offset, bytes: data, censusCategory: "static data"});
								addresses.set(key, offset);
								next = offset + data.length;
							}
						default:
					}
			}
		var classHashes = module.runtimeTypeIds == null ? [] : module.runtimeTypeIds.classHashes;
		if (classHashes.length > 0) {
			var offset = align(next, 8), data = HaxeBytes.alloc(classHashes.length * 4);
			for (index in 0...classHashes.length)
				data.setInt32(index * 4, classHashes[index]);
			segments.push({offset: offset, bytes: data, censusCategory: "reflection"});
			module.classHashTable = offset;
			next = offset + data.length;
		}
		module.classSubtreeEnds = -1;
		var classIds = program.classIds, subtrees = classIds.subtrees;
		if (classHashes.length > 0 && classIds.ofProgram && subtrees != null) {
			var offset = align(next, 8), data = HaxeBytes.alloc(classHashes.length * 4);
			// An id no class has ends where it begins.
			for (id in 0...classHashes.length)
				data.setInt32(id * 4, id);
			for (name => id in classIds.ids) {
				var subtree = subtrees.get(name);
				if (id < classHashes.length && subtree != null)
					data.setInt32(id * 4, subtree.end);
			}
			segments.push({offset: offset, bytes: data, censusCategory: "reflection"});
			module.classSubtreeEnds = offset;
			next = offset + data.length;
		}
		return {addresses: addresses, segments: segments, end: align(next, 8)};
	}

	/** Whether the class id in `classId` lies in `ranges` (flattened half-open, `IrClassTypeTests.covered`), as an `i32`. */
	public static function classIdIn(classId:Int, ranges:Array<Int>):Array<WasmInstruction> {
		var code:Array<WasmInstruction> = [];
		appendClassIdIn(code, classId, ranges);
		return code;
	}

	/** Appends `classIdIn` to `code`. */
	public static function appendClassIdIn(code:Array<WasmInstruction>, classId:Int, ranges:Array<Int>):Void {
		var at = 0;
		while (at < ranges.length) {
			code.push(LocalGet(classId));
			code.push(I32Const(ranges[at]));
			code.push(I32Sub);
			code.push(I32Const(ranges[at + 1] - ranges[at]));
			code.push(I32LtU);
			if (at > 0)
				code.push(I32Or);
			at += 2;
		}
	}

	/**
	 * The types the runtime type test answers from an object's class id besides classes with an id (which the subtree ends answer):
	 * each interface and each class without an id, by type id, with the class id ranges it covers (`IrClassTypeTests.covered`); a type
	 * no class with an id is drops out. Empty unless `module.classSubtreeEnds` is placed.
	 */
	public static function classIdTests(program:IrProgram, module:WasmModule):Array<{typeId:Int, ranges:Array<Int>}> {
		var classIds = program.classIds,
			subtrees = classIds.subtrees,
			tests:Array<{typeId:Int, ranges:Array<Int>}> = [];
		if (module.classSubtreeEnds < 0 || subtrees == null)
			return tests;
		var index = compiler.ir.IrProgramIndex.ofTables(program.objects, program.interfaces),
			types:Array<IrType> =
				[for (declaration in program.interfaces) Virtual(SymbolTable.intern(declaration.name))];
		for (object in program.objects)
			if (!object.isValue && !classIds.ids.exists(object.name))
				types.push(Obj(SymbolTable.intern(object.name)));
		for (type in types) {
			var ranges = compiler.ir.passes.objects.IrClassTypeTests.covered(classIds.ids, subtrees, index, false,
				type);
			if (ranges.length > 0)
				tests.push({typeId: module.runtimeTypeId(type), ranges: ranges});
		}
		return tests;
	}

	public static function staticDataKey(bytes:Array<Int>):String {
		var digits = "0123456789abcdef".utf8Bytes(), key = new StringBuilder();
		for (byte in bytes) {
			key.appendChar(digits.get(byte >>> 4));
			key.appendChar(digits.get(byte & 15));
		}
		return key.toString();
	}

	public static function isGcNativePointerType(type:IrType):Bool
		return switch type {
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER): true;
			case _: false;
		};

	public static function resultTypes(type:IrType):Array<WasmValueType>
		return (switch (type) {
			case Void: true;
			default: false;
		}) ? [] : [requireValueType(type)];

	public static function collectClosureTypes(module:WasmModule, program:IrProgram,
			?abi:WasmScalarAbi):Map<Int, WasmClosureTypes> {
		var result:Map<Int, WasmClosureTypes> = [];
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.CallClosure:
						var closureType = body.valueType(body.operand(row, 0));
						switch closureType {
							case Function(arguments, resultType):
								var type = closureFunctionType(closureType, arguments, resultType, abi);
								// Any closure may be an instance closure: a cast adapts closures as instance closures
								// (WasmLinearClosureAdapters).
								var key = compiler.ir.IrTypeIds.id(closureType);
								if (!result.exists(key)) result.set(key, {
									staticType: module.typeIndex(type),
									instanceType: module.typeIndex({
										parameters: [compiler.backend.wasm.WasmTypes.WasmValueType.I32]
											.concat(type.parameters),
										results: type.results
									})
								});
							default:
						}
					case IrOpcode.InstanceClosure:
						var name = body.symbol(row).name,
							outputType = body.valueType(body.output(row)),
							target = IrProgramIndex.of(program).func(name);
						if (target == null || target.arguments.length == 0)
							throw new InternalError('Wasm instance closure target "$name" has no receiver');
						var closureArguments = switch outputType {
							case Function(arguments, _): arguments;
							default: throw new InternalError('Wasm instance closure has an invalid function type');
						};
						var resultType = switch outputType {
							case Function(_, result): result;
							default: Void;
						};
						var closureSignature = closureFunctionType(outputType, closureArguments, resultType, abi),
							staticType = module.typeIndex(closureSignature),
							instanceType = module.typeIndex({
								parameters: [requireValueType(target.arguments[0].type)]
									.concat(closureSignature.parameters),
								results: closureSignature.results
							});
						var key = compiler.ir.IrTypeIds.id(outputType),
							existing = result.get(key);
						if (existing == null)
							result.set(key, {staticType: staticType, instanceType: instanceType});
						else
							existing.instanceType = instanceType;
					default:
				}
		}
		return result;
	}

	static function closureFunctionType(type:IrType, arguments:Array<IrType>, result:IrType,
			abi:Null<WasmScalarAbi>):WasmFunctionType {
		var keyId = compiler.core.Symbol.SymbolTable.known(IrTypeIdentity.text(type));
		if (abi == null || keyId.isNone() || !abi.scalarClosures.exists(keyId))
			return {parameters: [for (argument in arguments) requireValueType(argument)], results: resultTypes(result)};
		var parameters:Array<WasmValueType> = [],
			results:Array<WasmValueType> = [];
		for (argument in arguments)
			for (part in abi.valueTypes(argument))
				parameters.push(requireValueType(part));
		if ((switch (result) {
			case Void: false;
			default: true;
		}))
			for (part in abi.valueTypes(result))
			results.push(requireValueType(part));
		return {parameters: parameters, results: results};
	}

	/** Puts every named function in the table, sorted by name, or by `group` and then name. */
	public static function buildTableSlots(module:WasmModule, functions:Map<String, Int>,
			?group:(String) -> String):Map<String, Int> {
		var names = [for (fn in module.functions) if (functions.exists(fn.name)) fn.name];
		if (group == null)
			std.Comparison.sort(names);
		else {
			var groups = [for (name in names) name => group(name)];
			names.sort((left, right) -> {
				var order = std.Comparison.compare(groups.get(left), groups.get(right));
				order != 0 ? order : std.Comparison.compare(left, right);
			});
		}
		var slots:Map<String, Int> = [];
		for (index in 0...names.length) {
			slots.set(names[index], index);
			module.tableElements.push(requiredFunctionIndex(functions, names[index]));
		}
		module.tableMin = names.length;
		return slots;
	}

	public static function stringBytes(value:String, typeIds:WasmTypeIdPlan):HaxeBytes {
		var raw = HaxeBytes.ofString(value),
			bytes = HaxeBytes.alloc(WasmLayout.STRING_DATA_OFFSET + raw.length + 1);
		bytes.setInt32(0, typeIds.id(Bytes));
		bytes.setInt32(WasmLayout.STRING_LENGTH_OFFSET, raw.length);
		for (index in 0...raw.length)
			bytes.set(WasmLayout.STRING_DATA_OFFSET + index, raw.get(index));
		return bytes;
	}

	public static function zeroValue(type:IrType):Array<WasmInstruction>
		return switch type {
			case I64: [I64Const(0)];
			case F32: [F32Const(0.0)];
			case F64: [F64Const(0.0)];
			case Void: [];
			default: [I32Const(0)];
		};

	public static function align(value:Int, boundary:Int):Int
		return (value + boundary - 1) & ~(boundary - 1);

	/**
	 * The function a Wasm module exports as `main`: the program's own (`IrProgram.mainFunction`), as the module runs `__init` as its
	 * start function. A program made without `__entry` names none; its `main`, else `Main.main`, else its entry point.
	 */
	public static function mainOf(program:IrProgram):String {
		var main = program.mainFunction;
		if (main != null)
			return main;
		if (hasFunction(program, "main"))
			return "main";
		return hasFunction(program, "Main.main") ? "Main.main" : program.entryPoint;
	}

	public static function hasFunction(program:IrProgram, name:String):Bool {
		for (fn in program.functions)
			if (fn.name == name)
				return true;
		return false;
	}

	public static function hasExceptions(program:IrProgram):Bool {
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.BeginTry | IrOpcode.EndTry | IrOpcode.Catch | IrOpcode.Throw | IrOpcode.Rethrow:
						return true;
					default:
				}
		}
		return false;
	}

	public static function requiredGlobal(globals:Map<String, Int>, name:String):Int {
		var index = globals.get(name);
		if (index == null)
			throw new InternalError('Unknown Wasm global "$name"');
		return index;
	}

	public static function declaresNative(program:IrProgram, name:String):Bool {
		for (native in program.natives)
			if (native.name == name)
				return true;
		return false;
	}

	public static function requiredFunctionIndex(functions:Map<String, Int>, name:String):Int {
		var index = functions.get(name);
		if (index == null)
			throw new InternalError('Unknown Wasm function "$name"');
		return index;
	}

	public static function requireValueType(type:IrType):WasmValueType
		return switch type {
			case I32, Bool, EnumTag(_): I32;
			case I64: I64;
			// A sized integer (an array element's or a function result's type) is held in its compute type.
			case I8, U8, I16, U16, U32: I32;
			case U64: I64;
			case F32: F32;
			case F64: F64;
			case RawPtr, Bytes, ManagedBytes, Dyn, TypeRef, Array(_), Enum(_), Obj(_), Abstract(_), Virtual(_),
				Structure(_), Iterator(_), Function(_, _): I32;
			default: throw new InternalError('Wasm scalar backend does not yet support IR type ${compiler.ir.IrTypeIdentity.text(type)}');
		};
}

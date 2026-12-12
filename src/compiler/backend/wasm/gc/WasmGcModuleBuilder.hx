package compiler.backend.wasm.gc;

import compiler.core.Maps;
import compiler.ir.model.IrTypeTools;
import compiler.core.InternalError;
import compiler.ir.analysis.IrReachability;
import compiler.backend.wasm.lower.WasmScalarClosureEscapes;
import compiler.backend.wasm.WasmValueLayout;
import compiler.backend.wasm.lower.WasmFlattenValueFields;
import compiler.backend.Backend.BackendOptions;
import compiler.backend.MemoryContract.MemoryContractCodec;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrArrayNatives;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.Ir.IrCNative;
import compiler.ir.model.Ir.IrNative;
import compiler.ir.model.IrFunction;
import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.verify.IrVerifier;
import compiler.ir.model.IrObjectTable;
import compiler.ir.passes.scalars.IrScalarReplacement;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.lower.WasmFunctionLower;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmOpportunityCensus;
import compiler.backend.wasm.lower.WasmExceptionLowering;
import compiler.backend.wasm.gc.WasmGcMaps;
import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.backend.wasm.gc.WasmGcContext;
import compiler.backend.wasm.gc.WasmGcFunctionContext;
import compiler.backend.wasm.gc.WasmGcInterop;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.runtime.WasmFmod;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.incremental.WasmPatch;
import compiler.backend.wasm.gc.WasmGcRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmRepresentationSet;
import compiler.backend.wasm.runtime.WasmCAbi;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmModule.WasmDataSegment;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.runtime.RuntimeType;
import compiler.backend.wasm.incremental.WasmUnitCache;
import compiler.backend.wasm.lower.WasmOptimizer;
import compiler.backend.wasm.runtime.WasmCryptoRuntime;
import compiler.backend.wasm.runtime.WasmReflectionTable;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.backend.wasm.runtime.WasmTypedInterfaceTables;
import compiler.backend.wasm.runtime.WasmValueLaneRuntime;

/** Owns construction and lowering of a complete Wasm GC module. */
class WasmGcModuleBuilder {
	public static function compile(program:IrProgram, options:BackendOptions, patchChanged:Null<Array<String>>,
			scalarAccessors:Map<String, WasmGcValueArrayAccessors.WasmGcValueArrayScalarAccess>,
			?unitStore:compiler.query.StoredBackendUnits):compiler.backend.wasm.WasmCompilation {
		var importMemory = options.importMemory == true,
			contract = options.memoryContract,
			memoryBase = contract == null ? (options.memoryBase == null ? 0 : options.memoryBase) : contract.guestBase;
		if (options.wasmMemoryStats == true)
			throw new InternalError("Wasm GC lowering does not export linear-memory allocator statistics");
		if (contract != null) {
			if (!importMemory)
				throw new InternalError("A Wasm memory contract requires imported memory");
			MemoryContractCodec.validate(contract);
		}
		if (memoryBase < 0 || (memoryBase & 7) != 0)
			throw new InternalError('Wasm memory base must be a non-negative 8-byte-aligned value, got $memoryBase');
		var originalProgram = program;
		var exports = WasmModuleSupport.exportedFunctions(program, options.exports == null ? [] : options.exports),
			boundaryPlan = new WasmScalarAbi(program, exports, true),
			exportAdapters:Map<String, String> = [];
		program = WasmScalarClosureEscapes.rewrite(program, boundaryPlan.scalarClosures, exports, exportAdapters);
		// Closure escapes need their explicit logical adapters before the verifier
		// checks that inline values do not cross Dynamic boundaries unadapted.
		IrVerifier.verify(program);
		var exportRoots = [
			for (name in exports)
				exportAdapters.exists(name) ? exportAdapters.get(name) : name
		];
		var scalarAbi = new WasmScalarAbi(program, exportRoots, false, true);
		program = scalarAbi.rewrite();
		var fieldLowering = new WasmFlattenValueFields(program, name -> {
			var signature = scalarAbi.signatures.get(name);
			return signature != null && signature.throwsReceiver;
		}), inlineValueFields = true;
		program = fieldLowering.rewrite();
		scalarAbi.validate(program);
		var enumDeclarations = program.enums;
		if (options.developmentMetadata == false)
			program = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(program);
		var preferredEntry = WasmModuleSupport.hasFunction(program,
			"main") ? "main" : WasmModuleSupport.hasFunction(program, "Main.main") ? "Main.main" : program.entryPoint,
			exportedFunctions = exports,
			roots = exportRoots.copy();
		if (WasmModuleSupport.hasFunction(program, "__init"))
			roots.push("__init");
		var reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots);
		if (inlineValueFields) {
			var added = true;
			while (added) {
				added = scalarAbi.retainOriginals(reachable, roots);
				if (fieldLowering.retainOriginals(reachable, roots))
					added = true;
				if (scalarAbi.retainVirtualTargets(program, reachable, roots))
					added = true;
				if (added)
					reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots);
			}
		}
		validateGcSubset(program, reachable, preferredEntry);
		var usedNatives = IrReachability.natives(program, reachable),
			usedCNatives = reachableGcCNatives(program, reachable),
			requiresScratchMemory = false,
			requiresLinearMemory = false;
		for (native in program.cNatives)
			if (usedCNatives.exists(native.name)) {
				if ((switch (native.result) {
					case Bytes: true;
					default: false;
				}) || ((switch (native.result) {
					case ManagedBytes: true;
					default: false;
				}) && native.pointerLength != null) || native.fixedResult != null)
					requiresLinearMemory = true;
				for (index in 0...native.argumentModes.length)
					switch native.argumentModes[index] {
						case BytesInput(_) | BytesInputOutput(_) | BytesOutput(_) | BytesSize | Output | InputOutput
							| FixedInput(_, _, _) | FixedValue(_, _, _) | FixedOutput(_, _, _) | FixedInputOutput(_, _,
							_):
							requiresScratchMemory = true;
						case Value if ((switch (native.arguments[index]) {
							case Bytes: true;
							default: false;
						}) || (switch (native.arguments[index]) {
							case ManagedBytes: true;
							default: false;
						})): requiresScratchMemory = true;
						case Value:
					}
			}
		for (native in program.natives)
			if (usedNatives.exists(native.name) && native.symbol == "structGetUtf8")
				requiresLinearMemory = true;
		for (fn in program.functions)
			if (reachable.exists(fn.name)) {
				var body = fn.encodedBody();
				for (row in body.rows())
					switch body.opcode(row) {
						case IrOpcode.MemoryLoad | IrOpcode.MemoryStore | IrOpcode.SpanGet:
							requiresLinearMemory = true;
						default:
					}
			}

		WasmValueLaneRuntime.attach(program, reachable, usedNatives);

		var stringifiableEnums:Map<String, Bool> = usedNatives.exists("__std_string")
			? WasmModuleSupport.stringifiableEnums(program, reachable) : [];
		var plan = new WasmGcTypePlan(program, inlineValueFields, scalarAbi.signatures, scalarAbi.scalarClosures,
			scalarAbi.scalarVirtuals),
			module = new WasmModule(options.debugNames ? "haxeon" : null),
			globals:Map<String, Int> = [],
			functions:Map<String, Int> = [],
			methods:Map<String, String> = [],
			gcContext = new WasmGcContext(module, plan, functions, globals, methods),
			gcRepresentation = new WasmGcRepresentation(gcContext);
		gcContext.enumStringDescriptors = new EnumStringDescriptors(program, stringifiableEnums, enumDeclarations);
		module.runtimeTypeIds = plan.runtimeTypeIds;
		plan.addTo(module);
		module.importMemory = importMemory;
		module.sharedMemory = options.sharedMemory == true;
		if (module.sharedMemory) {
			if (!importMemory || contract == null)
				throw new InternalError("Shared Wasm memory requires imported memory and a bounded contract");
			module.memoryMax = WasmModuleSupport.memoryPages(contract.memorySize);
		}
		// Static data lives in an immutable GC array rather than linear memory, so a module
		// needs linear memory only for C FFI scratch space or an imported memory contract.
		var staticData = WasmModuleSupport.layoutStaticData(program, 8, reachable, module),
			staticDataInit = addGcStaticData(module, globals, plan, staticData),
			reflectionTable = WasmGcReflection.addTable(module, globals, plan, program),
			memoryEnd = memoryBase + 8;
		var scratchTop = -1;
		if (requiresScratchMemory || requiresLinearMemory || importMemory) {
			module.memoryMin = WasmModuleSupport.memoryPages(contract == null ? memoryEnd : contract.memorySize);
			module.exportMemory = !importMemory && (requiresScratchMemory || requiresLinearMemory);
		}
		if (requiresScratchMemory) {
			scratchTop = module.globals.length;
			module.globals.push({type: I32, mutable: true, init: [I32Const(memoryEnd)]});
		}
		addGcCNativeImports(module, functions, program, usedCNatives);
		addGcRuntimeImports(module, functions, program, usedNatives, options.wasmHostStacks == true);
		// The program's functions come before the runtime's, so a runtime function calls any of them by index: a failed
		// check calls `std.RuntimeError.raise` (ADR 0033).
		for (object in program.objects)
			for (method in object.methods)
				methods.set(object.name + "." + method.name, method.functionName.name);
		for (fn in program.functions) {
			if (!reachable.exists(fn.name))
				continue;
			if (fn.name == "__entry" && preferredEntry != "__entry")
				continue;
			var scalarSignature = scalarAbi.signatures.get(fn.name),
				type = scalarSignature == null ? plan.wasmFunctionType([for (argument in fn.arguments) argument.type],
					fn.result) : plan.scalarSignatureType(scalarSignature);
			functions.set(fn.name, module.addFunction(new WasmFunction(fn.name, type)));
		}
		addGcRuntimeNativeFunctions(module, functions, plan, gcRepresentation, program, usedNatives,
			options.wasmHostStacks == true);
		for (native in program.natives)
			if (usedNatives.exists(native.name)) {
				var reflection = WasmGcReflection.define(module, functions, globals, plan, gcRepresentation, program,
					native);
				if (reflection != null)
					functions.set(native.name, reflection);
			}
		WasmCryptoRuntime.link(module, functions, program, usedCNatives, options.standardLibrary);
		// Reserved once every import exists and before the runtime helpers are lowered, so they all call it; its body
		// needs every class's toString index and is defined later.
		if (usedNatives.exists("__std_string"))
			functions.set("__std_string",
				module.addFunction(new WasmFunction("__std_string", plan.wasmFunctionType([Dyn], Bytes))));
		for (name in [
			"__std_is_of_type",
			"__std_is_exact_type",
			"__exception_matches",
			"__closure_is_of_type"
		])
			if (usedNatives.exists(name)) {
				// An exception's match is the subtype test: one body serves both.
				var test = name == "__exception_matches" ? "__std_is_of_type" : name, built = functions.get(test);
				functions.set(name,
					built != null ? built : addGcTypeTest(module, functions, plan, gcRepresentation, test));
			}
		addGcMapRuntimeFunctions(module, functions, plan, program, usedNatives);
		WasmGcValueArrays.register(gcContext, module, functions, plan, program, usedNatives, scalarAccessors);
		WasmGcDynamicArrays.register(module, functions, plan, gcRepresentation, program, usedNatives);
		addGcMapProjectionFunctions(module, functions, plan, program, reachable);
		var scratchAllocator = -1;
		if (requiresScratchMemory) {
			scratchAllocator = addGcScratchAllocator(module, scratchTop);
		}
		var gcInterop = new WasmGcInterop(gcContext, scratchTop, scratchAllocator,
			gcPointerReleaseFunctionIndices(program, reachable, functions));
		// Records hold roots in an Array<ManagedBytes>; without one, no pointer field borrows GC bytes.
		if (requiresScratchMemory
			&& Lambda.exists(plan.arrayElementTypes(), element -> Type.enumEq(element, ManagedBytes)))
			gcInterop.addRootRelocator(module);
		var representation:WasmRepresentationSet = new WasmRepresentationSet(gcRepresentation, gcRepresentation,
			gcRepresentation, gcInterop, gcRepresentation,
			context -> {
				var functionContext = new WasmGcFunctionContext(gcContext, context.body, context.exceptionTag,
					context.allocateLocal),
					functionRepresentation = gcRepresentation.forFunctionContext(functionContext),
					functionInterop = gcInterop.forFunctionContext(functionContext);
				return new WasmRepresentationSet(functionRepresentation, functionRepresentation, functionRepresentation,
					functionInterop, functionRepresentation, null);
			});
		var receiverExceptions = false;
		for (name => signature in scalarAbi.signatures)
			if (signature.throwsReceiver && reachable.exists(name))
				receiverExceptions = true;
		var exceptionTagType:Null<Int> = (WasmModuleSupport.hasExceptions(program) || receiverExceptions)
			? module.typeIndex({
				parameters: [representation.values.valueType(Dyn)],
				results: []
			}) : null,
			exceptionTag:Null<Int> = exceptionTagType == null ? null : 0;
		module.exceptionTagType = exceptionTagType;
		for (field in program.staticFields) {
			globals.set(field.name, module.globals.length);
			module.globals.push({
				type: representation.values.valueType(field.type),
				mutable: true,
				init: representation.values.zeroValue(IrTypeTools.valueType(field.type))
			});
		}
		var closureTypes = collectGcClosureTypes(module, plan, program);
		addGcClosureThunks(module, plan, functions, program, reachable);
		var closureAdapters = WasmGcClosureAdapters.reserve(module, plan, functions, program, reachable);
		var tableSlots = WasmModuleSupport.buildTableSlots(module, functions);
		gcContext.tableSlots = tableSlots;
		if (usedNatives.exists("__std_string")) {
			addGcEnumStringTable(module, plan, gcContext, gcRepresentation);
			defineGcStdString(module, functions, plan, gcRepresentation, gcContext);
		}
		// The generated query consumes a static-closure marker solely to identify its target. Resolve it after scalar ABI rewriting.
		for (fn in program.functions) {
			var body = fn.encodedBody(), markers:Map<Int, String> = [];
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.StaticClosure)
					markers.set(body.output(row), body.symbol(row).name);
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (!StringTools.startsWith(name, "$wasm:closure-receiver:"))
						continue;
					if (body.operandCount(row) != 2 || !markers.exists(body.operand(row, 1)))
						throw new InternalError('Missing static closure marker for $name');
					var target = markers.get(body.operand(row, 1)),
						existing = gcContext.closureProbeQueryTargets.get(name);
					if (existing != null && existing != target)
						throw new InternalError('Conflicting closure adapter markers for $name');
					gcContext.closureProbeQueryTargets.set(name, target);
					gcContext.closureProbeTargets.set(target, true);
				}
		}
		// A marker may be elided only when its sole use is its matching receiver query.
		for (fn in program.functions) {
			var body = fn.encodedBody(), markers:Map<Int, String> = [], uses:Map<Int, Int> = [];
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.StaticClosure
					&& gcContext.closureProbeTargets.exists(body.symbol(row).name))
					markers.set(body.output(row), body.symbol(row).name);
			for (row in body.rows())
				for (index in 0...body.operandCount(row)) {
					var input = body.operand(row, index);
					if (!markers.exists(input))
						continue;
					// Only as the second operand of its own query, so never in a terminator or a phi.
					if (body.opcode(row) != IrOpcode.Call || body.operandCount(row) != 2 || index != 1
						|| gcContext.closureProbeQueryTargets.get(body.symbol(row).name) != markers.get(input))
						throw new InternalError('Closure adapter marker escapes its receiver query in ${fn.name}');
					uses.set(input, (uses.exists(input) ? uses.get(input) : 0) + 1);
				}
			for (id in markers.keys())
				if (uses.get(id) != 1)
					throw new InternalError('Closure adapter marker is not used exactly once in ${fn.name}');
		}
		if (reflectionTable != null)
			WasmReflectionTable.fill(reflectionTable.bytes, program, tableSlots, plan.runtimeTypeIds);
		closureAdapters.define(functions, gcRepresentation, tableSlots);

		var scalarLayout = new WasmValueLayout(program),
			scalarObjects = IrObjectTable.of([for (object in program.objects)
				object.name => {
					name:object.name,
						isValue:object.isValue,
						nativeLayout:object.nativeLayout,
						base:object.base,
						interfaces:object.interfaces,
						fields:inlineValueFields ? scalarLayout.fields(object.fields) : object.fields,
						methods:object.methods
				}]);
		var scalarScratch = new compiler.ir.model.IrPassScratch();
		var unitCache = unitStore == null ? null : new WasmUnitCache(unitStore,
			WasmUnitCache.GC_FORMAT, options, program, module, gcContext.functions,
			gcContext.globals, [], gcContext.methods, tableSlots, staticData.addresses, closureTypes, [
				exceptionTag == null ? -1 : exceptionTag,
				plan.objectRootTypeIndex,
				plan.staticDataTypeIndex
			], gcContext.closureProbeQueryTargets);
		var deferredCompaction:Map<Int, Bool> = [];
		for (fn in program.functions) {
			if (!reachable.exists(fn.name) || (fn.name == "__entry" && preferredEntry != "__entry"))
				continue;
			var functionIndex = WasmModuleSupport.requiredFunctionIndex(functions, fn.name);
			var signature = scalarAbi.signatures.get(fn.name),
				body = signature != null
					&& signature.throwsReceiver ? fn : IrScalarReplacement.rewriteBody(fn, scalarObjects, scalarScratch,
					true);
			try {
				if (unitCache != null) {
					var fnType = module.functionType(functionIndex),
						fp = unitCache.fingerprint(body, functionIndex, []),
						reused = unitCache.tryReuse(body, functionIndex, fnType, fp);
					if (reused != null) {
						module.setFunction(functionIndex, reused);
						continue;
					}
					var beforeFuncs = module.functions.length,
						beforeTypes = module.types.length,
						beforeGlobals = module.globals.length,
						beforeData = module.data.length;
					module.setFunction(functionIndex,
						WasmFunctionLower.lower(module, body, gcContext.functions, fnType, null,
						-1, 0, 0, 0, gcContext.globals, [],
						gcContext.methods, closureTypes, tableSlots, exceptionTag, [], program, representation,
						staticData.addresses, false, false, null, null));
					deferredCompaction.set(functionIndex, true);
					unitCache.noteLowered(body, functionIndex, fp, module, beforeFuncs, beforeTypes, beforeGlobals,
						beforeData);
				} else {
					module.setFunction(functionIndex,
						WasmFunctionLower.lower(module, body, gcContext.functions, module.functionType(functionIndex),
						null, -1, 0, 0, 0, gcContext.globals, [],
						gcContext.methods, closureTypes, tableSlots, exceptionTag, [], program, representation,
						staticData.addresses, false, false, null, null));
					deferredCompaction.set(functionIndex, true);
				}
			} catch (error:Dynamic) {
				throw new InternalError('Wasm GC lowering failed in ${fn.name}: ${Std.string(error)}');
			}
		}
		WasmTypedInterfaceTables.lower(module, functions, tableSlots, plan.objectRootTypeIndex);
		// Only a patch replaces table entries from outside; a release module keeps its table to itself.
		module.exportTable = module.tableMin != null && options.developmentMetadata != false;
		if (options.developmentMetadata != false) {
			module.customSections.push({name: "haxeon.patch",
				bytes: WasmPatch.manifest(originalProgram, patchChanged)});
			module.customSections.push({name: "haxeon.patch.slots", bytes: WasmPatch.tableManifest(tableSlots)});
		}
		if (contract != null)
			module.customSections.push({
				name: MemoryContractCodec.SECTION_NAME,
				bytes: MemoryContractCodec.encode(contract)
			});
		var entry = functions.get(preferredEntry);
		if (entry == null)
			throw new InternalError('Wasm GC entry point $preferredEntry was not emitted');
		var init = WasmModuleSupport.hasFunction(program, "__init") ? functions.get("__init") : null;
		var startInit:Null<Array<WasmInstruction>> = staticDataInit;
		if (reflectionTable != null)
			startInit = (startInit == null ? [] : startInit).concat(reflectionTable.init);
		module.start = startInit == null ? init : addGcStartFunction(module, startInit, init);
		module.exports.push({name: "main", functionIndex: entry});
		for (exported in exportedFunctions) {
			var exportIndex = functions.get(exportAdapters.exists(exported) ? exportAdapters.get(exported) : exported);
			if (exportIndex == null)
				throw new InternalError('Wasm GC export "$exported" is not a reachable function');
			module.exports.push({name: exported, functionIndex: exportIndex});
		}
		WasmOptimizer.compactAndOptimizeModule(module, deferredCompaction);
		// The legacy form stays available for engines without try_table, such as WAMR's interpreter.
		if (options.wasmLegacyExceptions != true)
			WasmExceptionLowering.lower(module);
		if (options.wasmGcAllocationCount == true)
			instrumentGcAllocations(module);
		if (unitCache != null)
			unitCache.finalize(module);
		WasmOpportunityCensus.report(module, "wasm-gc");
		return {
			artifact: {target: options.target, bytes: WasmEncoder.encode(module)},
			runtimeTypeIds: plan.runtimeTypeIds,
			reusedFunctions: unitCache == null ? 0 : unitCache.reusedFunctions
		};
	}

	static function instrumentGcAllocations(module:WasmModule):Void {
		var counter = module.globals.length;
		module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
		for (fn in module.functions) {
			if (fn.encodedBody != null)
				continue;
			var body:Array<WasmInstruction> = [];
			for (instruction in fn.body) {
				switch instruction {
					case StructNew(_) | StructNewDefault(_) | ArrayNew(_) | ArrayNewDefault(_) | ArrayNewData(_, _):
						body.push(GlobalGet(counter));
						body.push(I32Const(1));
						body.push(I32Add);
						body.push(GlobalSet(counter));
					default:
				}
				body.push(instruction);
			}
			fn.body.splice(0, fn.body.length);
			for (instruction in body)
				fn.body.push(instruction);
		}
		compiler.backend.wasm.WasmModuleSupport.addMemoryStatExport(module, "__allocation_count", [GlobalGet(counter)]);
	}

	/**
	 * Store static data in one passive segment behind a global immutable i32 array. Returns the
	 * instructions that fill the global, which must run before any Haxe code, or null without data.
	 */
	static function addGcStaticData(module:WasmModule, globals:Map<String, Int>, plan:WasmGcTypePlan,
			staticData:{
				addresses:Map<String, Int>,
				segments:Array<WasmDataSegment>,
				end:Int
			}):Null<Array<WasmInstruction>> {
		if (staticData.segments.length == 0)
			return null;
		if (plan.staticDataTypeIndex < 0)
			throw new InternalError("Wasm GC static data has no planned array type");
		var blob = haxe.io.Bytes.alloc(staticData.end);
		for (segment in staticData.segments)
			blob.blit(segment.offset, segment.bytes, 0, segment.bytes.length);
		module.data.push({
			offset: 0,
			bytes: blob,
			passive: true,
			censusCategory: "static data"
		});
		var global = module.globals.length;
		module.globals.push({
			type: Ref({nullable: true, heap: Type(plan.staticDataTypeIndex)}),
			mutable: true,
			init: [RefNull(Type(plan.staticDataTypeIndex))]
		});
		globals.set(WasmGcRepresentation.STATIC_DATA_GLOBAL, global);
		return [
			I32Const(0),
			I32Const(staticData.end >> 2),
			ArrayNewData(plan.staticDataTypeIndex, module.data.length - 1),
			GlobalSet(global)
		];
	}

	/** Start function that fills the static data global, then runs Haxe static initialization. */
	static function addGcStartFunction(module:WasmModule, staticDataInit:Array<WasmInstruction>, init:Null<Int>):Int {
		var body = staticDataInit.copy();
		if (init != null)
			body.push(Call(init));
		body.push(Return);
		return module.addFunction(new WasmFunction("__haxeon_start", {parameters: [], results: []}, [], body));
	}

	static function validateGcSubset(program:IrProgram, reachable:Map<String, Bool>, preferredEntry:String):Void {
		var usedNatives = IrReachability.natives(program, reachable),
			directCNatives = WasmModuleSupport.reachableCNatives(program, reachable),
			usedCNatives = reachableGcCNatives(program, reachable);
		for (native in program.natives)
			if (usedNatives.exists(native.name) && !isSupportedGcNative(program, native.name)) {
				throw new InternalError('Wasm GC lowering does not support runtime native "${native.name}" yet');
			}
		for (native in program.cNatives)
			if (usedCNatives.exists(native.name)) {
				if (directCNatives.exists(native.name) && isGcPointerRelease(program, native))
					throw new InternalError('Wasm GC native release function "${native.name}" is callable only by owned pointer or byte-result cleanup');
				if (isGcPointerRelease(program, native))
					validateGcPointerReleaseImport(native);
				else
					validateGcCNative(native);
				if (WasmModuleSupport.isGcNativePointerType(native.result) && native.pointerOwnership == "owned") {
					if (native.pointerRelease == null)
						throw new InternalError('Wasm GC C native "${native.name}" is missing its owned pointer release symbol');
					validateGcPointerRelease(native, requiredCNativeBySymbol(program, native.pointerRelease));
				}
				if ((switch (native.result) {
					case ManagedBytes: true;
					default: false;
				}) && native.pointerLength != null) {
					var lengthNative = requiredCNativeBySymbol(program, native.pointerLength);
					validateGcCNative(lengthNative);
					validateGcPointerLength(native, lengthNative);
					if (native.pointerOwnership == "owned") {
						if (native.pointerRelease == null)
							throw new InternalError('Wasm GC C native "${native.name}" is missing its owned pointer release symbol');
						validateGcPointerRelease(native, requiredCNativeBySymbol(program, native.pointerRelease));
					}
				}
			}
		var declaredFunctions:Map<String, Bool> = [];
		for (fn in program.functions)
			declaredFunctions.set(fn.name, true);
		var declaredCNatives:Map<String, Bool> = [];
		for (native in program.cNatives)
			declaredCNatives.set(native.name, true);
		var bodyGraph = new IrBodyGraph();
		for (fn in program.functions) {
			if (!reachable.exists(fn.name) || (fn.name == "__entry" && preferredEntry != "__entry"))
				continue;
			var body = fn.encodedBody(), graph = bodyGraph.reset(body);
			for (id in graph.order) {
				var block = body.blockIndex(id), row = body.firstRow(block);
				while (row >= 0) {
					if (!body.opcode(row).isTerminator() && !supportedRow(program, body, row, declaredFunctions,
						declaredCNatives))
						throw new InternalError('Wasm GC lowering does not support ${body.opcode(row).name()} '
							+ '${rowTarget(body, row)}in "${fn.name}" yet');
					row = body.nextRow(row);
				}
			}
		}
	}

	/** Whether the Wasm GC lowering handles row `row` of `body`. */
	static function supportedRow(program:IrProgram, body:IrBody, row:Int, declaredFunctions:Map<String, Bool>,
			declaredCNatives:Map<String, Bool>):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi | IrOpcode.ConstVoid | IrOpcode.ConstInt | IrOpcode.ConstInt64 | IrOpcode.ConstFloat
				| IrOpcode.ConstBool
				| IrOpcode.ConstNull | IrOpcode.TypeValue | IrOpcode.GlobalGet | IrOpcode.TypeDescriptor
				| IrOpcode.GlobalSet
				| IrOpcode.Add | IrOpcode.Sub | IrOpcode.Mul | IrOpcode.Div | IrOpcode.Mod | IrOpcode.BitAnd
				| IrOpcode.BitXor
				| IrOpcode.BitOr | IrOpcode.ShiftLeft | IrOpcode.ShiftRight | IrOpcode.UnsignedShiftRight
				| IrOpcode.Less
				| IrOpcode.LessEqual | IrOpcode.Equal | IrOpcode.NewObject | IrOpcode.ValueInit | IrOpcode.FieldGet
				| IrOpcode.FieldSet | IrOpcode.ArrayGet | IrOpcode.ArraySet | IrOpcode.ArraySize | IrOpcode.IteratorNew
				| IrOpcode.IteratorHasNext | IrOpcode.IteratorNext | IrOpcode.MakeEnum | IrOpcode.EnumIndex
				| IrOpcode.EnumField | IrOpcode.IntToFloat | IrOpcode.IntToInt64 | IrOpcode.Int64ToInt
				| IrOpcode.Int64ToFloat
				| IrOpcode.FloatToInt | IrOpcode.UnsignedLess | IrOpcode.UnsignedLessEqual | IrOpcode.UnsignedDiv
				| IrOpcode.UnsignedMod | IrOpcode.UnsignedToFloat | IrOpcode.FloatToFloat | IrOpcode.BeginTry
				| IrOpcode.EndTry | IrOpcode.Catch | IrOpcode.ConstString | IrOpcode.StaticDataAddress
				| IrOpcode.PointerOffset | IrOpcode.MemoryLoad | IrOpcode.SpanGet | IrOpcode.MemoryStore
				| IrOpcode.ToDyn
				| IrOpcode.SafeCast
				| IrOpcode.ToVirtual | IrOpcode.Upcast | IrOpcode.ExactCast | IrOpcode.ClassId:
				true;
			case IrOpcode.Call:
				var name = body.symbol(row).name;
				name == WasmScalarAbi.RETURN_MARKER || name == WasmScalarAbi.RETHROW_MARKER
					|| name == compiler.ir.names.IrReceiverCheck.NAME
					|| name == compiler.ir.names.IrReferenceIdentity.NAME
					|| compiler.ir.passes.scalars.IrScalarWordBits.matches(name)
					|| name == compiler.ir.passes.values.IrValueLaneReference.PACK
					|| name == compiler.ir.passes.values.IrValueLaneReference.UNPACK || declaredFunctions.exists(name)
					|| isSupportedGcNative(program, name);
			case IrOpcode.CNativeCall:
				declaredCNatives.exists(body.symbol(row).name);
			case IrOpcode.StaticClosure:
				var name = body.symbol(row).name;
				declaredFunctions.exists(name) || isSupportedGcNative(program, name);
			case IrOpcode.InstanceClosure:
				var receiver = body.valueType(body.operand(row, 0));
				declaredFunctions.exists(body.symbol(row).name)
					&& (isObjectReference(receiver) || isVirtualReference(receiver) || receiver.match(Dyn));
			case IrOpcode.CallClosure:
				isFunctionType(body.valueType(body.operand(row, 0)));
			case IrOpcode.MethodCall:
				var receiver = body.valueType(body.operand(row, 0));
				isObjectReference(receiver) || isVirtualReference(receiver);
			default:
				false;
		};

	/** The symbol an unsupported row names, followed by a space, for its message. */
	static function rowTarget(body:IrBody, row:Int):String
		return switch body.opcode(row) {
			case IrOpcode.Call | IrOpcode.CNativeCall | IrOpcode.StaticClosure | IrOpcode.InstanceClosure
				| IrOpcode.MethodCall:
				'${body.symbol(row).name} ';
			default: "";
		};

	static function isObjectReference(type:IrType):Bool
		return switch type {
			case Obj(_): true;
			default: false;
		};

	static function isVirtualReference(type:IrType):Bool
		return switch type {
			case Virtual(_): true;
			default: false;
		};

	static function isFunctionType(type:IrType):Bool
		return switch type {
			case Function(_, _): true;
			default: false;
		};

	/** One shared function per Dynamic type test native, each testing a value against every type in the program. */
	static function addGcTypeTest(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			representation:WasmGcRepresentation, name:String):Int {
		var locals:Array<WasmLocal> = [], nextLocal = 2, allocateLocal:WasmValueType->Int = type -> {
			locals.push({type: type});
			return nextLocal++;
		};
		var resultLocal = allocateLocal(I32),
			body = representation.forFunction({allocateLocal: allocateLocal, exceptionTag: null,
				body: null}).typeTestBody(name, 0, 1, resultLocal);
		body.push(LocalGet(resultLocal));
		body.push(Return);
		var index = module.addFunction(new WasmFunction(name, plan.wasmFunctionType([Dyn, TypeRef], Bool), locals,
			body));
		functions.set(name, index);
		return index;
	}

	/** Add typed field readers without changing the constructor structs or their allocation. */
	static function addGcEnumStringTable(module:WasmModule, plan:WasmGcTypePlan, context:WasmGcContext,
			representation:WasmGcRepresentation):Void {
		var model = context.enumStringDescriptors;
		if (model == null || model.groups.length == 0)
			return;
		// These short names are only debug labels; dispatch uses table indices.
		var accessors:Map<String, Array<Int>> = [], matchers:Map<String, Int> = [], serial = 0;
		for (entry in model.groups) {
			var matcher = module.addFunction(new WasmFunction('esm${serial++}', plan.wasmFunctionType([Dyn], Bool), [],
				[
					LocalGet(0),
					RefTest({nullable: false, heap: Type(plan.enumType(entry.name))}),
					Return
				]));
			matchers.set(entry.name, module.tableElements.length);
			module.tableElements.push(matcher);
			var slots:Array<Int> = [];
			for (index in 0...entry.cases.length) {
				var fields = entry.cases[index].parameters;
				if (fields.length == 0) {
					slots.push(-1);
					continue;
				}
				var locals:Array<WasmLocal> = [], next = 2, allocate:WasmValueType->Int = type -> {
					locals.push({type: type});
					return next++;
				};
				var body = representation.forFunction({allocateLocal: allocate, exceptionTag: null, body: null})
					.enumStringAccessorBody(entry.name, index, fields);
				var fn = module.addFunction(new WasmFunction('esf${serial++}', plan.wasmFunctionType([Dyn, I32], Dyn),
					locals, body));
				slots.push(module.tableElements.length);
				module.tableElements.push(fn);
			}
			accessors.set(entry.name, slots);
		}
		module.tableMin = module.tableElements.length;
		var table = new WasmGcEnumStringTable(model, accessors, matchers),
			segment = module.data.length;
		module.data.push({
			offset: 0,
			bytes: table.bytes,
			passive: true,
			censusCategory: "enum string descriptors"
		});
		// Keep formatter-only types outside the program's recursive group so enum type identity is unchanged.
		var dataTypeIndex = module.addType({
			finalType: true,
			supertypes: [],
			composite: Array({type: table.narrow ? I16 : Value(I32), mutable: false})
		});
		var cacheTypeIndex = module.addType({
			finalType: true,
			supertypes: [],
			composite: Array({type: Value(Ref({nullable: true, heap: Type(plan.bytesTypeIndex)})), mutable: true})
		});
		var dataGlobal = module.globals.length;
		module.globals.push({
			type: Ref({nullable: true, heap: Type(dataTypeIndex)}),
			mutable: true,
			init: [RefNull(Type(dataTypeIndex))]
		});
		var cacheGlobal = module.globals.length;
		module.globals.push({
			type: Ref({nullable: true, heap: Type(cacheTypeIndex)}),
			mutable: true,
			init: [RefNull(Type(cacheTypeIndex))]
		});
		context.enumStringTable = {
			segment: segment,
			words: table.words,
			names: table.names,
			dataGlobal: dataGlobal,
			cacheGlobal: cacheGlobal,
			dataTypeIndex: dataTypeIndex,
			cacheTypeIndex: cacheTypeIndex,
			narrow: table.narrow
		};
	}

	/**
	 * Std.string of a Dynamic value tests the value against every class in the program, so its call sites, runtime
	 * helpers included, share one function instead of each carrying that dispatch. Its index is reserved early and
	 * its body defined here, once every class's toString has an index.
	 */
	static function defineGcStdString(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			representation:WasmGcRepresentation,
			context:WasmGcContext):Void {
		if (context.enumStringTable != null) {
			var nameLocals:Array<WasmLocal> = [], nextName = 1, allocateName:WasmValueType->Int = type -> {
				nameLocals.push({type: type});
				return nextName++;
			};
			var nameResult = allocateName(plan.valueType(Bytes)),
				nameBody = representation.forFunction({
					allocateLocal: allocateName,
					exceptionTag: null,
					body: null
				}).enumStringNameBody(0, nameResult);
			nameBody.push(LocalGet(nameResult));
			nameBody.push(Return);
			functions.set("__haxeon_enum_string_name",
				module.addFunction(new WasmFunction("__haxeon_enum_string_name", plan.wasmFunctionType([I32], Bytes),
				nameLocals, nameBody)));
		}
		if ((context.enumStringDescriptors != null && context.enumStringDescriptors.hasPayload)
			|| !Maps.isEmpty(plan.mapTypes)) {
			var concatLocals:Array<WasmLocal> = [],
				concatNext = 2,
				allocateConcat:WasmValueType->Int = type -> {
					concatLocals.push({type: type});
					return concatNext++;
				};
			var concatResult = allocateConcat(plan.valueType(Bytes)),
				concatBody = representation.forFunction({
					allocateLocal: allocateConcat,
					exceptionTag: null,
					body: null
				}).enumStringConcatBody(0, 1, concatResult);
			concatBody.push(LocalGet(concatResult));
			concatBody.push(Return);
			functions.set("__dynamic_text_concat",
				module.addFunction(new WasmFunction("__dynamic_text_concat", plan.wasmFunctionType([
					Bytes,
					Bytes
				], Bytes), concatLocals, concatBody)));
		}
		var locals:Array<WasmLocal> = [], nextLocal = 1, allocateLocal:WasmValueType->Int = type -> {
			locals.push({type: type});
			return nextLocal++;
		};
		var resultLocal = allocateLocal(plan.valueType(Bytes)),
			body = representation.forFunction({allocateLocal: allocateLocal, exceptionTag: null,
				body: null}).stdStringBody(0, resultLocal);
		body.push(LocalGet(resultLocal));
		body.push(Return);
		module.setFunction(WasmModuleSupport.requiredFunctionIndex(functions, "__std_string"),
			new WasmFunction("__std_string", plan.wasmFunctionType([Dyn], Bytes), locals, body));
	}

	static function addGcMapRuntimeFunctions(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			program:IrProgram,
			used:Map<String, Bool>):Void {
		for (native in program.natives)
			if (used.exists(native.name)) {
				var parts = WasmModuleSupport.mapNativeParts(native.name),
					walkOperation = RuntimeType.walkOperation(native.symbol);
				if (parts != null)
					functions.set(native.name,
						WasmGcMaps.add(module, functions, plan, native, parts.mapName, parts.operation));
				else if (walkOperation != null)
					functions.set(native.name, WasmGcMaps.addWalkFunction(module, plan, native.name, walkOperation));
			}
	}

	/** The runtime natives the host provides. Imports take the first function indices, so these come before any function. */
	static function addGcRuntimeImports(module:WasmModule, functions:Map<String, Int>, program:IrProgram,
			used:Map<String, Bool>, hostStacks:Bool):Void {
		for (native in program.natives)
			if (used.exists(native.name)
				&& (isGcRuntimeMathImport(native.symbol) || isGcRuntimeSystemImport(native.symbol)
				|| (hostStacks && isHostStackNative(native.symbol)))) {
				var parameters = [for (argument in native.arguments) WasmModuleSupport.requireValueType(argument)],
					results = switch native.result {
						case Void: [];
						case _: [WasmModuleSupport.requireValueType(native.result)];
					},
						importModule = native.library == null || native.library == "" ? "env" : native.library,
						importName = native.symbol;
				functions.set(native.name, module.addImport(importModule, importName, {
					parameters: parameters,
					results: results
				}));
			}
	}

	static function addGcRuntimeNativeFunctions(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			representation:WasmGcRepresentation,
			program:IrProgram, used:Map<String, Bool>, hostStacks:Bool):Void {
		// Without CompileOptions.wasmHostStacks a stack has no bytes, and the module imports nothing for it.
		for (native in program.natives)
			if (used.exists(native.name) && !hostStacks && isHostStackNative(native.symbol))
				functions.set(native.name,
					module.addFunction(new WasmFunction(native.name,
					plan.wasmFunctionType(native.arguments, native.result),
					[], [I32Const(0), Return])));
		// Every check calls `std.RuntimeError.raise` itself (ADR 0033): the runtime keeps nothing.
		for (native in program.natives)
			if (used.exists(native.name) && native.symbol == "__runtime_error_install")
				functions.set(native.name,
					module.addFunction(new WasmFunction(native.name,
					plan.wasmFunctionType(native.arguments, native.result), [], [Return])));
		for (native in program.natives)
			if (used.exists(native.name) && native.symbol == WasmModuleSupport.IDENTITY_HASH)
				functions.set(native.name, addIdentityHash(module, plan, native));
		for (native in program.natives)
			if (used.exists(native.name) && native.symbol == "__math_fmod")
				functions.set(native.name,
					module.addFunction(new WasmFunction(native.name,
					plan.wasmFunctionType(native.arguments, native.result), WasmFmod.locals(),
					WasmFmod.body())));
		// Inline runtime calls also need real functions when their addresses escape.
		// Keep aliases under their declared names while lowering their ABI symbols.
		var addressed:Map<String, Bool> = [];
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.StaticClosure)
					addressed.set(body.symbol(row).name, true);
		}
		for (native in program.natives)
			if (used.exists(native.name)
				&& !functions.exists(native.name)
				&& (addressed.exists(native.name)
				|| native.name == "__string_compare_full"
				|| native.name == "__math_ceil"
				|| native.name == "__math_floor"
				|| native.name == "__math_round"
				|| native.name == "__math_sqrt"
				|| native.name == "__math_abs"
				|| native.name == "__math_min"
				|| native.name == "__math_max")) {
				var functionType = plan.wasmFunctionType(native.arguments, native.result),
					locals:Array<WasmLocal> = [],
					nextLocal = native.arguments.length,
					allocateLocal:WasmValueType->Int = type -> {
						var index = nextLocal++;
						locals.push({type: type});
						return index;
					};
				var functionRepresentation = representation.forFunction({
					allocateLocal: allocateLocal,
					exceptionTag: null,
					body: null
				});
				var arguments = [
					for (index in 0...native.arguments.length)
						new IrValue(index, native.name + "_argument_" + index, native.arguments[index])
				],
					result = new IrValue(-1, native.name + "_result", native.result),
					resultLocal = (switch (native.result) {
						case Void: true;
						default: false;
					}) ? -1 : allocateLocal(plan.valueType(native.result)),
						bodyResult = functionRepresentation.lowerRuntimeCall(native.symbol, result, arguments,
						resultLocal,
						[for (index in 0...arguments.length) index]),
						body = switch bodyResult {
					case Handled(instructions): instructions;
					case UseDefault: throw new InternalError('Wasm GC runtime native "${native.name}" has no wrapper implementation');
				};
				if ((switch (native.result) {
					case Void: false;
					default: true;
				}))
					body.push(LocalGet(resultLocal));
				body.push(Return);
				functions.set(native.name,
					module.addFunction(new WasmFunction(native.name, functionType, locals, body)));
			}
	}

	/**
	 * `runtime.IdentityHash.of`: an object's hash is in its header (`WasmGcTypePlan.IDENTITY_HASH_FIELD`), given the first
	 * time it is asked for from a counter, mixed so consecutive objects spread over a table, with its low bit set so it is
	 * never the 0 of an object not hashed yet. A value that is not an object hashes to 0.
	 */
	static function addIdentityHash(module:WasmModule, plan:WasmGcTypePlan, native:compiler.ir.model.Ir.IrNative):Int {
		var type = plan.wasmFunctionType(native.arguments, native.result), root = plan.objectRootTypeIndex;
		if (root < 0)
			return module.addFunction(new WasmFunction(native.name, type, [], [I32Const(0), Return]));
		var counter = module.globals.length;
		module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
		var object = 1, hash = 2, field = WasmGcTypePlan.IDENTITY_HASH_FIELD;
		return module.addFunction(new WasmFunction(native.name, type, [
			{type: Ref({nullable: true, heap: Type(root)})},
			{type: I32}
		], [
			LocalGet(0),
			RefTest({nullable: false, heap: Type(root)}),
			I32Eqz,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(0),
			RefCast({nullable: false, heap: Type(root)}),
			LocalTee(object),
			StructGet(root, field),
			LocalTee(hash),
			If(null),
			LocalGet(hash),
			Return,
			End,
			GlobalGet(counter),
			I32Const(1),
			I32Add,
			LocalTee(hash),
			GlobalSet(counter)
		].concat(WasmModuleSupport.mixIdentityHash(hash)).concat([
			I32Const(1),
			I32Or,
			LocalSet(hash),
			LocalGet(object),
			LocalGet(hash),
			StructSet(root, field),
			LocalGet(hash),
			Return
		])));
	}

	static function isGcRuntimeMathImport(symbol:Null<String>):Bool {
		return switch symbol {
			case "__math_pow", "__math_cos", "__math_sin", "__math_tan", "__math_atan2", "__math_exp",
				"__math_log": true;
			default: false;
		};
	}

	static function isHostStackNative(symbol:Null<String>):Bool
		return symbol == WasmModuleSupport.HOST_STACK_CAPTURE || symbol == WasmModuleSupport.HOST_STACK_BYTE;

	static function isGcRuntimeSystemImport(symbol:Null<String>):Bool {
		return switch symbol {
			case "sys_time", "__sys_monotonic_time", "sys_cpu_time", "sys_thread_cpu_time", "sys_process_memory",
				"sys_getpid", "sys_sleep",
				"sys_get_char", "sys_exit",
				"native_alloc", "native_free": true;
			default: false;
		};
	}

	/** Whether the Wasm GC runtime implements the native with runtime symbol `name` (checked against std's declarations). */
	public static function isSupportedGcRuntimeNative(name:String):Bool {
		// The interface dispatch's exact class test and the type tests' class id are lowered at their calls (WasmFunctionLower).
		if (name == compiler.ir.analysis.IrExactTypeFacts.TEST
			|| name == compiler.ir.passes.objects.IrClassTypeTests.CLASS_ID
			|| name == compiler.ir.names.IrRuntimeFailure.NAME)
			return true;
		if (name == "__value_iterator_new" || name == "__value_iterator_array" || name == "__value_iterator_advance")
			return true;
		if (WasmGcValueArrays.supports(name) || WasmFunctionLower.isInt64Native(name))
			return true;
		if (WasmModuleSupport.mapNativeParts(name) != null || RuntimeType.walkOperation(name) != null
			|| IrArrayNatives.parse(name) != null
			|| WasmGcDynamicArrays.isOperation(name))
			return true;
		return switch name {
			case "__array_join_bytes", "__math_ceil", "__math_floor",
				"__math_pow", "__math_cos", "__math_sin", "__math_tan", "__math_sqrt", "__math_abs", "__math_min",
				"__math_max", "__math_atan2",
				"__math_fmod", "__math_round", "__math_exp", "__math_log",
				"__math_is_finite", "__math_is_nan",
				"__box_sized_i8", "__box_sized_u8", "__box_sized_i16", "__box_sized_u16", "__box_sized_u32",
				"__box_sized_u64",
				"__std_int_f64", "__std_int_dynamic", "__std_string", "__std_is_of_type", "__std_is_exact_type",
				"__exception_matches",
				"__closure_is_of_type", "__reflect_is_object", "__dynamic_equal", "__dynamic_object_type_id",
				"fun_compare", "__reflect_is_function",
				"__reflect_is_enum", "__haxeon_varargs_call", "__reflect_object_field", "__reflect_object_set_field",
				"__reflect_object_field_count",
				"__reflect_object_field_name", "__reflect_object_delete_field", "__f64_to_i64_bits",
				"__i64_to_f64_bits", "__f32_to_i32_bits",
				"__i32_to_f32_bits", "__float_to_f32_bits", "__f32_bits_to_float",
				"__bytes_alloc", "__bytes_of_string", "__string_utf8_length", "__string_byte_at", "__string_byte_slice",
				"__bytes_set_utf8", "__bytes_length",
				"__bytes_get", "__bytes_try_set",
				"__bytes_try_blit", "__bytes_get_i32", "__bytes_get_float", "__bytes_get_double", "__bytes_try_set_i32",
				"__bytes_try_set_float", "__bytes_try_set_double", "getI8", "setI8",
				"getU8", "setU8", "getI16", "setI16", "getU16", "setU16", "getI32", "setI32", "getI64", "setI64",
				"getF32", "setF32", "getF64", "setF64",
				"__bytes_view", "__bytes_sub", "__bytes_compare", "__bytes_to_string", "__bytes_get_string",
				"structCopy", "structCopyPointer",
				"structSetBorrowedBytes", "structUtf8Copy", "structSetUtf8", "structSlice", "structStorage",
				"structGetRoots", "structSetRoots", "structFromLinear",
				"structToLinear", "nativePointerFromAddress", "nativeCallbackFromIndex", "nativeCallbackIndex",
				"nativeCallbackPointer",
				"structGetPointer", "structGetUtf8",
				"native_pointer_close", "native_pointer_is_closed", "native_pointer_owned_from_slot", "__string_length",
				"__string_char_at",
				"__string_char_code_at", "__string_concat", "__string_equal", "__string_hash", "__string_compare_full",
				"__string_starts_with", "__string_ends_with",
				"__int64_to_string", "__string_index_of", "__string_index_of_from",
				"__string_last_index_of",
				"__string_last_index_of_from", "__string_to_lower_case", "__string_to_upper_case", "__string_split",
				"__string_substring",
				"__string_from_char_code", "__wasm_memory_load_i32", "__runtime_ascii_string", "__runtime_set_ascii",
				WasmModuleSupport.HOST_STACK_CAPTURE, WasmModuleSupport.HOST_STACK_BYTE,
				"sys_time",
				"__sys_monotonic_time",
				"sys_cpu_time", "sys_thread_cpu_time",
				"sys_process_memory", "sys_getpid", "sys_sleep", "sys_get_char", "sys_exit", "native_alloc",
				"native_free", "__runtime_error_install", WasmModuleSupport.IDENTITY_HASH: true;
			default: false;
		};
	}

	static function validateGcCNative(native:IrCNative):Void {
		if (native.argumentModes.length != native.arguments.length)
			throw new InternalError('Wasm GC C native "${native.name}" has invalid argument ABI metadata');
		if (native.pointerSize != null && native.pointerSize != 4)
			throw new InternalError('Wasm GC C native "${native.name}" requires a 32-bit HXI pointer ABI for Wasm linear scratch addresses');
		if (native.fixedResult != null
			&& (!native.fixedResult.pointerFree
			|| native.fixedResult.size <= 0
			|| native.fixedResult.size > 0x10000000
			|| native.fixedResult.alignment <= 0
			|| native.fixedResult.alignment > 0x10000
			|| (native.fixedResult.alignment & (native.fixedResult.alignment - 1)) != 0))
			throw new InternalError('Wasm GC C native "${native.name}" requires a pointer-free fixed aggregate result layout');
		for (index in 0...native.arguments.length)
			switch native.argumentModes[index] {
				case Value:
					try
						gcCNativeValueType(native.arguments[index])
					catch (error:Dynamic)
						throw new InternalError('Wasm GC C native "${native.name}" value argument $index is unsupported: $error');
				case BytesInput(lengthArgument):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| lengthArgument < 0
						|| lengthArgument >= native.arguments.length
						|| !compiler.ir.verify.IrVerifier.validByteInputCount(native.arguments[lengthArgument]))
						throw new InternalError('Wasm GC C native "${native.name}" requires byte input with an integer length');
				case BytesInputOutput(lengthArgument):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| lengthArgument < 0
						|| lengthArgument >= native.arguments.length
						|| !compiler.ir.verify.IrVerifier.validByteInputCount(native.arguments[lengthArgument]))
						throw new InternalError('Wasm GC C native "${native.name}" requires mutable byte input with an integer length');
				case BytesOutput(sizeArgument):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| sizeArgument < 0
						|| sizeArgument >= native.arguments.length
						|| (switch (native.arguments[sizeArgument]) {
						case ManagedBytes: false;
						default: true;
					})
						|| (switch (native.argumentModes[sizeArgument]) {
						case BytesSize: false;
						default: true;
					}))
						throw new InternalError('Wasm GC C native "${native.name}" requires a GC byte size pointer for output buffers');
				case BytesSize:
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('Wasm GC C native "${native.name}" requires a GC byte view for output size pointers');
				case FixedInput(size, alignment, _) | FixedValue(size, alignment, _) | FixedOutput(size, alignment,
					_) | FixedInputOutput(size, alignment, _):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| size <= 0
						|| size > 0x10000000
						|| alignment <= 0
						|| alignment > 0x10000
						|| (alignment & (alignment - 1)) != 0)
						throw new InternalError('Wasm GC C native "${native.name}" requires a managed byte buffer with a valid fixed aggregate layout');
				case Output | InputOutput:
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('Wasm GC C native "${native.name}" requires a managed byte buffer for scalar output pointers');
			}
		switch native.result {
			case Void:
			case I32, Bool, I64, F32, F64, RawPtr:
				gcCNativeValueType(native.result);
			case Bytes:
			case ManagedBytes if (native.fixedResult != null):
			case ManagedBytes if (native.pointerLength != null):
				if (native.pointerOwnership != "borrowed" && native.pointerOwnership != "owned")
					throw new InternalError('Wasm GC C native "${native.name}" requires borrowed or owned pointer metadata');
			case Abstract("native_pointer")
				if (native.pointerLength == null
				&& (native.pointerOwnership == "borrowed"
				|| (native.pointerOwnership == "owned" && native.pointerRelease != null))):
			case Abstract("native_pointer"):
				throw new InternalError('Wasm GC C native "${native.name}" requires borrowed or releasable owned opaque pointer metadata');
			case _:
				throw new InternalError('Wasm GC C native "${native.name}" has unsupported result type ${Std.string(native.result)}');
		}
	}

	static function addGcMapProjectionFunctions(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			program:IrProgram,
			reachable:Map<String, Bool>):Void {
		var bodyGraph = new IrBodyGraph();
		for (fn in program.functions) {
			if (!reachable.exists(fn.name))
				continue;
			var body = fn.encodedBody(), graph = bodyGraph.reset(body);
			for (id in graph.order) {
				var row = body.firstRow(body.blockIndex(id));
				while (row >= 0) {
					var output = body.output(row);
					if (body.opcode(row) == IrOpcode.Call && output.exists() && !body.valueType(output).match(Void))
						addMapProjection(module, functions, plan, program, body.symbol(row).name,
							body.valueType(output));
					row = body.nextRow(row);
				}
			}
		}
	}

	/** The projection function a call of the map native `name` returning `result` needs, when it is a keys or values call. */
	static function addMapProjection(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			program:IrProgram,
			name:String, result:IrType):Void {
		var parts = WasmModuleSupport.mapNativeParts(name);
		if (parts == null || (parts.operation != "keys" && parts.operation != "values"))
			return;
		var native:Null<IrNative> = null;
		for (candidate in program.natives)
			if (candidate.name == name)
				native = candidate;
		if (native == null)
			throw new InternalError('Wasm GC map projection "$name" has no runtime declaration');
		var projectionName = WasmGcMaps.projectionName(name, result);
		if (!functions.exists(projectionName))
			functions.set(projectionName,
				WasmGcMaps.addProjectionForCall(module, plan, native, parts.mapName, parts.operation, result));
	}

	static function validateGcPointerLength(pointer:IrCNative, length:IrCNative):Void {
		if ((switch (length.result) {
			case I32: false;
			default: true;
		}) || pointer.arguments.length != length.arguments.length)
			throw new InternalError('Wasm GC C native "${pointer.name}" has an incompatible byte-result length import');
		for (index in 0...pointer.arguments.length)
			if (!Type.enumEq(pointer.arguments[index], length.arguments[index])
				|| (switch (pointer.argumentModes[index]) {
					case Value: false;
					default: true;
				}) || (switch (length.argumentModes[index]) {
				case Value: false;
				default: true;
			}))
				throw new InternalError('Wasm GC C native "${pointer.name}" requires scalar value arguments for its byte-result length import');
	}

	static function validateGcPointerRelease(pointer:IrCNative, release:IrCNative):Void {
		if (pointer.pointerOwnership != "owned"
			|| pointer.pointerRelease != release.symbol
			|| (switch (release.result) {
				case Void: false;
				default: true;
			})
				|| release.arguments.length != 1
				|| !isGcNativePointerArgument(release.arguments[0])
				|| (switch (release.argumentModes[0]) {
			case Value: false;
			default: true;
		}))
			throw new InternalError('Wasm GC C native "${pointer.name}" requires a void release import accepting one raw native pointer');
	}

	static function validateGcPointerReleaseImport(release:IrCNative):Void {
		if ((switch (release.result) {
			case Void: false;
			default: true;
		})
			|| release.arguments.length != 1
			|| !isGcNativePointerArgument(release.arguments[0])
			|| (switch (release.argumentModes[0]) {
			case Value: false;
			default: true;
		}))
			throw new InternalError('Wasm GC C release import "${release.name}" must accept one raw native pointer and return void');
	}

	static function isGcNativePointerArgument(type:IrType):Bool
		return switch type {
			case ManagedBytes | Abstract("native_pointer"): true;
			case _: false;
		};

	static function gcCNativeValueType(type:IrType):WasmValueType
		return switch type {
			case I32, Bool, Bytes, ManagedBytes, RawPtr: I32;
			case I64: I64;
			case F32: F32;
			case F64: F64;
			case Abstract("native_pointer"): I32;
			case Abstract("native_callback"): I32;
			case _: throw new InternalError('Wasm GC C ABI supports scalar arguments only, got ${Std.string(type)}');
		};

	static function addGcCNativeImports(module:WasmModule, functions:Map<String, Int>, program:IrProgram,
			used:Map<String, Bool>):Void {
		for (native in program.cNatives) {
			if (!used.exists(native.name) || native.library == WasmCryptoRuntime.LIBRARY)
				continue;
			var parameters:Array<WasmValueType> = [];
			if (isGcPointerRelease(program, native))
				parameters.push(I32);
			else
				for (index in 0...native.arguments.length)
					parameters.push(switch native.argumentModes[index] {
						case BytesInput(_) | BytesInputOutput(_) | BytesOutput(_) | BytesSize | Output | InputOutput
							| FixedInput(_, _, _) | FixedValue(_, _, _) | FixedOutput(_, _, _) | FixedInputOutput(_, _,
							_): I32;
						case Value: gcCNativeValueType(native.arguments[index]);
					});
			var results:Array<WasmValueType> = switch native.result {
				case Void: [];
				case ManagedBytes if (native.fixedResult != null): [I32];
				case ManagedBytes if (native.pointerLength != null): [I32];
				case _: [gcCNativeValueType(native.result)];
			};
			// Release imports take the raw pointer only; every other import follows the Wasm32 C ABI.
			var type:WasmFunctionType = isGcPointerRelease(program,
				native) ? {
					parameters: parameters, results: results
				} : WasmCAbi.of(native).importType(parameters, results),
				importModule = native.library == null || native.library == "" ? "env" : native.library,
				importName = native.symbol;
			functions.set(native.name, module.addImport(importModule, importName, type));
		}
	}

	static function addGcScratchAllocator(module:WasmModule, scratchTop:Int):Int {
		// Keep C pointers aligned even after arbitrary byte-slice allocations, including over-aligned structs.
		var body:Array<WasmInstruction> = [
			GlobalGet(scratchTop),
			LocalGet(1),
			I32Const(1),
			I32Sub,
			I32Add,
			I32Const(0),
			LocalGet(1),
			I32Sub,
			I32And,
			LocalTee(2),
			LocalGet(0),
			I32Add,
			LocalTee(3),
			GlobalSet(scratchTop),
			LocalGet(3),
			I32Const(65535),
			I32Add,
			I32Const(16),
			I32ShrU,
			LocalSet(4),
			MemorySize,
			LocalSet(5),
			LocalGet(5),
			LocalGet(4),
			I32LtS,
			If(null),
			LocalGet(4),
			LocalGet(5),
			I32Sub,
			MemoryGrow,
			I32Const(-1),
			I32Eq,
			If(null),
			Unreachable,
			End,
			End,
			LocalGet(2),
			Return
		];
		var type:WasmFunctionType = {parameters: [I32, I32], results: [I32]};
		return module.addFunction(new WasmFunction("__haxeon_gc_ffi_scratch_alloc", type, [
			{type: I32},
			{type: I32},
			{type: I32},
			{type: I32}
		], body));
	}

	static function isSupportedGcNative(program:IrProgram, name:String):Bool {
		if (StringTools.startsWith(name, "$wasm:closure-receiver:"))
			return true;
		if (isSupportedGcRuntimeNative(name))
			return true;
		for (native in program.natives)
			if (native.name == name)
				return isSupportedGcRuntimeNative(native.symbol)
					|| WasmModuleSupport.hostCNative(program, native.name) != null;
		return false;
	}

	static function reachableGcCNatives(program:IrProgram, reachable:Map<String, Bool>):Map<String, Bool> {
		var result = WasmModuleSupport.reachableCNatives(program, reachable);
		for (native in program.cNatives)
			if (result.exists(native.name)) {
				if ((switch (native.result) {
					case ManagedBytes: true;
					default: false;
				}) && native.pointerLength != null) {
					result.set(requiredCNativeBySymbol(program, native.pointerLength).name, true);
					if (native.pointerOwnership == "owned" && native.pointerRelease != null)
						result.set(requiredCNativeBySymbol(program, native.pointerRelease).name, true);
				} else if (WasmModuleSupport.isGcNativePointerType(native.result)
					&& native.pointerOwnership == "owned"
					&& native.pointerRelease != null)
					result.set(requiredCNativeBySymbol(program, native.pointerRelease).name, true);
			}
		for (symbol in gcPointerReleaseSymbols(program, reachable).keys())
			result.set(requiredCNativeBySymbol(program, symbol).name, true);
		return result;
	}

	static function isGcPointerRelease(program:IrProgram, candidate:IrCNative):Bool {
		for (native in program.cNatives)
			if (native.pointerOwnership == "owned" && native.pointerRelease == candidate.symbol
				&& (((switch (native.result) {
					case ManagedBytes: true;
					default: false;
				}) && native.pointerLength != null) || (WasmModuleSupport.isGcNativePointerType(native.result)
					&& native.pointerLength == null)))
					return true;
		return false;
	}

	static function requiredCNativeBySymbol(program:IrProgram, symbol:String):IrCNative {
		for (native in program.cNatives)
			if (native.symbol == symbol)
				return native;
		throw new InternalError('Wasm GC byte result references missing length import "$symbol"');
	}

	static function collectGcClosureTypes(module:WasmModule, plan:WasmGcTypePlan,
			program:IrProgram):Map<String, WasmClosureTypes> {
		var result:Map<String, WasmClosureTypes> = [];
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.CallClosure:
						// Any closure may be an adapter (WasmGcClosureAdapters), which is an instance closure.
						recordGcClosureType(module, plan, result, body.valueType(body.operand(row, 0)), true);
					case IrOpcode.StaticClosure:
						recordGcClosureType(module, plan, result, body.valueType(body.output(row)), false);
					case IrOpcode.InstanceClosure:
						recordGcClosureType(module, plan, result, body.valueType(body.output(row)), true);
					default:
				}
		}
		return result;
	}

	static function recordGcClosureType(module:WasmModule, plan:WasmGcTypePlan,
			closureTypes:Map<String, WasmClosureTypes>, closureType:IrType,
			includeInstance:Bool):Void {
		var key = compiler.ir.model.IrTypeIdentity.text(closureType),
			closureSignature = plan.closureFunctionType(closureType),
			staticType = module.typeIndex(closureSignature),
			existing = closureTypes.get(key);
		if (existing == null) {
			existing = {staticType: staticType, instanceType: null};
			closureTypes.set(key, existing);
		}
		if (includeInstance) {
			var instanceType = module.typeIndex({
				parameters: [Ref({nullable: true, heap: Any})].concat(closureSignature.parameters),
				results: closureSignature.results
			});
			if (existing.instanceType == null)
				existing.instanceType = instanceType;
			else if (existing.instanceType != instanceType)
				throw new InternalError('Wasm GC closure signature ${Std.string(closureType)} has conflicting instance call types');
		}
	}

	static function addGcClosureThunks(module:WasmModule, plan:WasmGcTypePlan, functions:Map<String, Int>,
			program:IrProgram,
			reachable:Map<String, Bool>):Void {
		var targets:Map<String, Bool> = [];
		for (fn in program.functions)
			if (reachable.exists(fn.name)) {
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.InstanceClosure)
						targets.set(body.symbol(row).name, true);
			}
		var names = [for (name in targets.keys()) name];
		names.sort(Reflect.compare);
		for (targetName in names) {
			var target = findFunction(program, targetName);
			if (target == null || target.arguments.length == 0)
				throw new InternalError('Wasm GC instance closure target "$targetName" has no receiver parameter');
			var receiverType:Null<String> = switch target.arguments[0].type {
				case Obj(name): name;
				case Dyn | Virtual(_) | Structure(_): null;
				default: throw new InternalError('Wasm GC instance closure target "$targetName" has unsupported receiver type ${Std.string(target.arguments[0].type)}');
			}, thunkName = gcClosureThunkName(targetName), functionIndex = functions.get(targetName);
			if (functionIndex == null)
				throw new InternalError('Wasm GC instance closure target "$targetName" is not reachable');
			if (functions.exists(thunkName))
				throw new InternalError('Wasm GC closure thunk name collides with function "$thunkName"');
			var scalar = plan.scalarSignatures.get(targetName),
				parameters = [Ref({nullable: true, heap: Any})]
					.concat([for (argument in target.arguments.slice(1)) plan.valueType(argument.type)]),
				results = scalar != null ? plan.scalarResultTypes(scalar) : switch target.result {
					case Void: [];
					default: [plan.valueType(target.result)];
				},
					type:WasmFunctionType = {parameters: parameters, results: results},
					thunkIndex = module.addFunction(new WasmFunction(thunkName, type));
			functions.set(thunkName, thunkIndex);
			var body:Array<WasmInstruction> = [LocalGet(0)];
			if (receiverType != null)
				body.push(RefCast({nullable: false, heap: Type(plan.objectType(receiverType))}));
			for (index in 1...target.arguments.length)
				body.push(LocalGet(index));
			body.push(Call(functionIndex));
			body.push(Return);
			module.setFunction(thunkIndex, new WasmFunction(thunkName, type, [], body));
		}
	}

	static function findFunction(program:IrProgram, name:String):Null<IrFunction> {
		for (fn in program.functions)
			if (fn.name == name)
				return fn;
		return null;
	}

	public static inline function gcClosureThunkName(target:String):String
		return "__haxeon_gc_closure_thunk_" + target;

	static function gcPointerReleaseSymbols(program:IrProgram, reachable:Map<String, Bool>):Map<String, Bool> {
		var result:Map<String, Bool> = [],
			usedCNatives = WasmModuleSupport.reachableCNatives(program, reachable);
		for (native in program.cNatives)
			if (usedCNatives.exists(native.name)
				&& native.pointerOwnership == "owned"
				&& native.pointerRelease != null
				&& ((WasmModuleSupport.isGcNativePointerType(native.result) && native.pointerLength == null)
				|| ((switch (native.result) {
					case ManagedBytes: true;
					default: false;
				}) && native.pointerLength != null)))
					result.set(native.pointerRelease, true);
		for (fn in program.functions)
			if (reachable.exists(fn.name)) {
				var body = fn.encodedBody(), strings:Map<Int, String> = [];
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.ConstString)
						strings.set(body.output(row), body.string(row));
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.Call && body.operandCount(row) == 7
						&& runtimeNativeSymbol(program, body.symbol(row).name) == "native_pointer_owned_from_slot") {
						// The release symbol is the sixth argument, a constant string.
						var release = strings.get(body.operand(row, 5));
						if (release != null && release != "")
							result.set(release, true);
					}
			}
		return result;
	}

	static function runtimeNativeSymbol(program:IrProgram, name:String):String {
		for (native in program.natives)
			if (native.name == name)
				return native.symbol;
		return name;
	}

	static function gcPointerReleaseFunctionIndices(program:IrProgram, reachable:Map<String, Bool>,
			functions:Map<String, Int>):Map<String, Int> {
		var result:Map<String, Int> = [],
			symbols = [for (symbol in gcPointerReleaseSymbols(program, reachable).keys()) symbol];
		symbols.sort(Reflect.compare);
		for (symbol in symbols) {
			var release = requiredCNativeBySymbol(program, symbol),
				functionIndex = functions.get(release.name);
			if (functionIndex == null)
				throw new InternalError('Wasm GC has no imported release function "$symbol"');
			result.set(symbol, functionIndex);
		}
		return result;
	}
}

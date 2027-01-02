package compiler.backend.wasm.gc;

import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.backend.Backend.BackendOptions;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrArrayNatives;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.Ir.IrCNative;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrBodyGraph;
import compiler.backend.wasm.WasmModulePipeline;
import compiler.backend.wasm.WasmModulePipeline.WasmModuleStages;
import compiler.backend.wasm.WasmRuntimeSupport;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.lower.WasmFunctionLower;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmRepresentationSet;
import compiler.backend.wasm.runtime.WasmCAbi;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmModule.WasmDataSegment;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.runtime.RuntimeType;
import compiler.backend.wasm.incremental.WasmUnitCache;
import compiler.backend.wasm.runtime.WasmCStringLength;
import compiler.backend.wasm.runtime.WasmBuiltinRuntime;
import compiler.backend.wasm.runtime.WasmReflectionTable;
import compiler.backend.wasm.runtime.WasmTypedInterfaceTables;
import runtime.ValueText;

/** Emits a complete Wasm GC module from the IR its target layer left (`WasmGcTargetIr`); it rewrites no IR. */
class WasmGcModuleBuilder {
	/** Emits the module of `lowered`, the program as the target layer left it (`WasmGcTargetIr`). */
	public static function compile(lowered:WasmGcTargetIr, options:BackendOptions, patchChanged:Null<Array<String>>,
			scalarAccessors:Map<String, WasmGcValueArrayAccessors.WasmGcValueArrayScalarAccess>,
			?unitStore:compiler.query.StoredBackendUnits,
			?targetCache:compiler.backend.wasm.WasmTargetCache):compiler.backend.wasm.WasmCompilation {
		if (options.wasmMemoryStats == true)
			throw new InternalError("Wasm GC lowering does not export linear-memory allocator statistics");
		var memoryConfig = WasmModulePipeline.validateMemoryConfig(options),
			importMemory = memoryConfig.importMemory,
			contract = memoryConfig.contract,
			memoryBase = memoryConfig.memoryBase;
		var program = lowered.program,
			enumDeclarations = lowered.enumDeclarations,
			scalarAbi = lowered.scalarAbi,
			preferredEntry = lowered.preferredEntry,
			reachable = lowered.reachable,
			usedNatives = lowered.usedNatives,
			usedCNatives = lowered.usedCNatives,
			exportedFunctions = lowered.exports,
			exportAdapters = lowered.exportAdapters;
		var requiresScratchMemory = false,
			requiresLinearMemory = false;
		for (native in program.cNatives)
			if (hasSymbol(usedCNatives, native.name)) {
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
		var usage = WasmModuleSupport.collectProgramUsage(program, reachable),
			usedGlobals = usage.usedGlobals;
		if (usage.usesLinearMemory)
			requiresLinearMemory = true;
		var stringifiableEnums:Map<String, Bool> = usedNatives.exists("__std_string")
			? WasmModuleSupport.stringifiableEnums(program, reachable, usedNatives) : [];
		var checking = options.checkReuse == true,
			typeIdPlan = targetCache == null ? null : targetCache.typeIdPlan(program, checking),
			cachedValues = targetCache == null ? null : targetCache.valueLayout(program, checking);
		var plan = new WasmGcTypePlan(program, true, scalarAbi.signatures, scalarAbi.scalarClosures,
			scalarAbi.scalarVirtuals, reachable, usedNatives, usedCNatives, usedGlobals, typeIdPlan, cachedValues,
			usage.usesStaticData),
			module = new WasmModule(options.debugNames ? "haxeon" : null),
			globals:Map<String, Int> = [],
			functions:Map<String, Int> = [],
			methods:Map<String, String> = [],
			gcContext = new WasmGcContext(module, plan, functions, globals, methods,
				options.developmentMetadata == false),
			gcRepresentation = new WasmGcRepresentation(gcContext);
		var filteredStringifiableEnums:Map<String, Bool> = [
			for (name => value in stringifiableEnums)
				if (value && plan.hasEnumType(name)) name => true
		];
		gcContext.enumStringDescriptors = new EnumStringDescriptors(program, filteredStringifiableEnums,
			enumDeclarations);
		module.runtimeTypeIds = plan.runtimeTypeIds;
		plan.addTo(module);
		WasmModulePipeline.configureModuleMemory(module, options, memoryConfig);
		// Static data lives in an immutable GC array rather than linear memory, so a module
		// needs linear memory only for C FFI scratch space or an imported memory contract.
		// When linear memory is imported without a partitioned v1 guest range, FFI scratch buffers
		// are explicitly allocated from the host allocator (haxeon_runtime.native_alloc / native_free)
		// instead of reserving a fixed linear-memory guest partition.
		var hostManagedScratch = importMemory
			&& (contract == null ? memoryBase
			== 0 : compiler.backend.MemoryContract.MemoryContractCodec.isHostManaged(contract));
		var staticData = WasmModuleSupport.layoutStaticData(program, 8, reachable, module),
			staticDataInit = addGcStaticData(module, globals, plan, staticData),
			reflectionTable = WasmGcReflection.addTable(module, globals, plan, program, usedNatives, reachable),
			memoryEnd = memoryBase + 8;
		var scratchChunk = -1, scratchTop = -1, scratchEnd = -1;
		if (requiresScratchMemory || requiresLinearMemory || importMemory) {
			module.memoryMin = hostManagedScratch
				? 0 : WasmModuleSupport.memoryPages(contract == null ? memoryEnd : contract.memorySize);
			module.exportMemory = !importMemory && (requiresScratchMemory || requiresLinearMemory);
		}
		if (requiresScratchMemory) {
			if (hostManagedScratch) {
				scratchChunk = module.globals.length;
				module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
				scratchTop = module.globals.length;
				module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
				scratchEnd = module.globals.length;
				module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
			} else {
				scratchTop = module.globals.length;
				module.globals.push({type: I32, mutable: true, init: [I32Const(memoryEnd)]});
			}
		}
		addGcCNativeImports(module, functions, program, usedCNatives);
		addGcRuntimeImports(module, functions, program, usedNatives, options.wasmHostStacks == true);
		var nativeAllocImport = -1, nativeFreeImport = -1;
		if (requiresScratchMemory && hostManagedScratch) {
			nativeAllocImport = findOrAddHostImport(module, "haxeon_runtime", "native_alloc", {
				parameters: [I32],
				results: [I32]
			});
			nativeFreeImport = findOrAddHostImport(module, "haxeon_runtime", "native_free", {
				parameters: [I32],
				results: []
			});
		}
		// Link built-in C runtime kernels first so their pre-encoded bodies stay at the lowest indices and
		// do not pin guest functions behind `lastOpaque` during Wasm ICF.
		WasmBuiltinRuntime.linkAll(module, functions, program, usedCNatives, options.standardLibrary);
		// The program's functions come before the runtime's, so a runtime function calls any of them by index: a failed
		// check calls `std.RuntimeError.raise` (ADR 0033).
		WasmModulePipeline.populateMethods(program, methods);
		for (fn in program.functions) {
			if (!reachable.exists(fn.symbol.symbolId()))
				continue;
			if (fn.name == "__entry" && preferredEntry != "__entry")
				continue;
			var scalarSignature = scalarAbi.signatures.get(fn.symbol.symbolId()),
				type = scalarSignature == null ? plan.wasmFunctionType([for (argument in fn.arguments) argument.type],
					fn.result) : plan.scalarSignatureType(scalarSignature);
			functions.set(fn.name, module.addFunction(new WasmFunction(fn.name, type)));
		}
		registerBoundaryFunctions(gcContext, module, program, usedNatives, usedCNatives, requiresScratchMemory,
			requiresLinearMemory);
		// Before the runtime natives: equality among them compares closures by identity (WasmClosureIdentity).
		var closureAdapters = WasmGcClosureAdapters.reserve(module, plan, functions, program, reachable);
		addGcRuntimeNativeFunctions(module, functions, plan, gcRepresentation, program, usedNatives,
			options.wasmHostStacks == true);
		for (native in program.natives)
			if (usedNatives.exists(native.name)) {
				var reflection = WasmGcReflection.define(module, functions, globals, plan, gcRepresentation, program,
					native, usedNatives, reachable);
				if (reflection != null)
					functions.set(native.name, reflection);
			}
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
		addGcWalkRecordFunctions(module, functions, plan, program, usedNatives);
		WasmGcValueArrays.register(gcContext, module, functions, plan, program, usedNatives, scalarAccessors);
		WasmGcDynamicArrays.register(module, functions, plan, gcRepresentation, program, usedNatives);
		var scratchAllocator = -1, scratchRestorer = -1;
		if (requiresScratchMemory) {
			if (hostManagedScratch) {
				scratchAllocator = addGcHostScratchAllocator(module, scratchChunk, scratchTop, scratchEnd,
					nativeAllocImport);
				scratchRestorer = addGcHostScratchRestorer(module, scratchChunk, scratchTop, scratchEnd,
					nativeFreeImport);
			} else {
				scratchAllocator = addGcScratchAllocator(module, scratchTop);
			}
		}
		var gcInterop = new WasmGcInterop(gcContext, scratchChunk, scratchTop, scratchAllocator, scratchRestorer,
			gcPointerReleaseFunctionIndices(program, reachable, functions));
		// Records hold roots in an Array<ManagedBytes>; without one, no pointer field borrows GC bytes.
		if (requiresScratchMemory
			&& plan.arrayElementTypes().any(element -> runtime.EnumOf.enumEq(element, ManagedBytes)))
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
		for (id => signature in scalarAbi.signatures)
			if (signature.throwsReceiver && reachable.exists(id))
				receiverExceptions = true;
		var exceptionTagType:Null<Int> = (WasmModuleSupport.hasExceptions(program) || receiverExceptions)
			? module.typeIndex({
				parameters: [representation.values.valueType(Dyn)],
				results: []
			}) : null,
			exceptionTag:Null<Int> = exceptionTagType == null ? null : 0;
		module.exceptionTagType = exceptionTagType;
		for (field in program.staticFields) {
			if (!usedGlobals.exists(compiler.core.Symbol.SymbolTable.intern(field.name)))
				continue;
			globals.set(field.name, module.globals.length);
			module.globals.push({
				type: representation.values.valueType(field.type),
				mutable: true,
				init: representation.values.zeroValue(IrTypeTools.valueType(field.type))
			});
		}
		var closureTypes = collectGcClosureTypes(module, plan, program, reachable);
		addGcClosureThunks(module, plan, functions, program, reachable);
		var tableSlots = WasmModuleSupport.buildTableSlots(module, functions);
		gcContext.tableSlots = tableSlots;
		if (usedNatives.exists("__std_string")) {
			addGcEnumStringTable(module, plan, gcContext, gcRepresentation);
			defineGcStdString(module, functions, plan, gcRepresentation, gcContext);
		}
		// The generated query consumes a static-closure marker solely to identify its target. Resolve it after scalar ABI rewriting.
		var receiverQueries = new SymbolMap<Bool>();
		for (native in program.natives)
			if (native.symbol == compiler.ir.passes.scalars.IrScalarClosures.RECEIVER_QUERY)
				receiverQueries.set(SymbolTable.intern(native.name), true);
		if (!receiverQueries.isEmpty()) {
			for (fn in program.functions) {
				var body = fn.encodedBody(), markers:Map<Int, String> = [];
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.StaticClosure)
						markers.set(body.output(row), body.symbol(row).name);
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.Call) {
						var sym = body.symbol(row);
						if (!receiverQueries.exists(sym.symbolId()))
							continue;
						var name = sym.name;
						var target = body.operandCount(row) == 2 ? markers.get(body.operand(row, 1)) : null;
						if (target == null)
							throw new InternalError('Missing static closure marker for $name');
						var existing = gcContext.closureProbeQueryTargets.get(name);
						if (existing != null && existing != target)
							throw new InternalError('Conflicting closure adapter markers for $name');
						gcContext.closureProbeQueryTargets.set(name, target);
						gcContext.closureProbeTargets.set(target, true);
					}
			}
		}
		// A marker may be elided only when its sole use is its matching receiver query.
		if (!compiler.core.Maps.isEmpty(gcContext.closureProbeTargets)) {
			for (fn in program.functions) {
				var body = fn.encodedBody(), markers:Map<Int, String> = [], uses:Map<Int, Int> = [];
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.StaticClosure
						&& gcContext.closureProbeTargets.exists(body.symbol(row).name))
						markers.set(body.output(row), body.symbol(row).name);
				if (compiler.core.Maps.isEmpty(markers))
					continue;
				for (row in body.rows())
					for (index in 0...body.operandCount(row)) {
						var input = body.operand(row, index);
						if (!markers.exists(input))
							continue;
						// Only as the second operand of its own query, so never in a terminator or a phi.
						if (body.opcode(row) != IrOpcode.Call || body.operandCount(row) != 2 || index != 1
							|| gcContext.closureProbeQueryTargets.get(body.symbol(row).name) != markers.get(input))
							throw new InternalError('Closure adapter marker escapes its receiver query in ${fn.name}');
						uses.set(input, (uses.get(input) ?? 0) + 1);
					}
				for (id in markers.keys())
					if (uses.get(id) != 1)
						throw new InternalError('Closure adapter marker is not used exactly once in ${fn.name}');
			}
		}
		if (reflectionTable != null)
			WasmReflectionTable.fill(reflectionTable.bytes, program, tableSlots, plan.runtimeTypeIds, usedNatives,
				reachable);
		closureAdapters.define(functions, gcRepresentation, tableSlots);
		var functionsById = WasmModulePipeline.symbolIndexMap(gcContext.functions),
			globalsById = WasmModulePipeline.symbolIndexMap(gcContext.globals);
		var valueEqualBody:Null<IrFunction> = null,
			enumEqualBodies:Array<IrFunction> = [];
		for (index in 0...program.functions.length) {
			var name = program.functions[index].name,
				loweredFn = lowered.bodies[index];
			if (loweredFn == null)
				continue;
			if (name == WasmGcValueEquality.FUNCTION)
				valueEqualBody = loweredFn;
			else if (WasmGcEnumEquality.isTargetFunction(name))
				enumEqualBodies.push(loweredFn);
		}
		var lowerEqualityThunk = (irThunk:IrFunction, fnType:WasmFunctionType) -> WasmFunctionLower.lower(module,
			irThunk, functionsById, fnType, (cast null:WasmLayout), -1, 0, 0, globalsById, [], closureTypes,
			tableSlots, exceptionTag, [], program, representation, staticData.addresses, false, false, null, null);
		var valueDynamicEqualDefined = WasmGcValueEquality.tryDefine(module, plan, gcContext, valueEqualBody,
			functions, exceptionTag, lowerEqualityThunk);
		var enumDynamicEqualDefined:Map<String, Bool> = [];
		for (enumEqualBody in enumEqualBodies)
			if (WasmGcEnumEquality.tryDefine(module, plan, gcContext, enumEqualBody, functions, exceptionTag,
				lowerEqualityThunk))
				enumDynamicEqualDefined.set(enumEqualBody.name, true);

		var unitCache = unitStore == null ? null : new WasmUnitCache(unitStore,
			WasmUnitCache.GC_FORMAT, options, program, module, gcContext.functions,
			gcContext.globals, [], gcContext.methods, tableSlots, staticData.addresses, closureTypes, [
				exceptionTag == null ? -1 : exceptionTag,
				plan.objectRootTypeIndex,
				plan.enumRootTypeIndex,
				plan.staticDataTypeIndex,
				scratchChunk,
				scratchTop,
				scratchAllocator,
				scratchRestorer
			].concat(plan.closureSignatureDigest()).concat(plan.enumIdsDigest()), gcContext.closureProbeQueryTargets,
			gcContext.unitLiterals(), targetCache);
		var deferredCompaction:Map<Int, Bool> = [];
		if (unitCache != null) {
			var bodies:Array<IrFunction> = [], indices:Array<Int> = [];
			for (index in 0...program.functions.length) {
				var fn = program.functions[index], body = lowered.bodies[index];
				if (body == null || enumDynamicEqualDefined.exists(fn.name)
					|| (valueDynamicEqualDefined && fn.name == WasmGcValueEquality.FUNCTION))
					continue;
				bodies.push(body);
				indices.push(WasmModuleSupport.requiredFunctionIndex(functions, fn.name));
			}
			unitCache.prepareFingerprints(bodies, indices);
		}
		for (index in 0...program.functions.length) {
			var fn = program.functions[index], loweredBody = lowered.bodies[index];
			if (loweredBody == null)
				continue;
			if (valueDynamicEqualDefined && fn.name == WasmGcValueEquality.FUNCTION)
				continue;
			if (enumDynamicEqualDefined.exists(fn.name))
				continue;
			// The lowering closure below captures it, and a capture is not narrowed there.
			var body:IrFunction = loweredBody;
			var functionIndex = WasmModuleSupport.requiredFunctionIndex(functions, fn.name);
			try {
				WasmModulePipeline.lowerFunctionWithCache(module, unitCache, deferredCompaction, body, functionIndex,
					[], fnType -> WasmFunctionLower.lower(module, body, functionsById, fnType, (cast null:WasmLayout),
					-1, 0, 0, globalsById, [], closureTypes, tableSlots, exceptionTag, [], program,
					representation, staticData.addresses, false, false, null, null));
			} catch (error:Exception) {
				throw new InternalError('Wasm GC lowering failed in ${fn.name}: ${ValueText.of(error)}');
			}
		}
		WasmTypedInterfaceTables.lower(module, program, functions, tableSlots, plan.objectRootTypeIndex);
		// Only a patch replaces table entries from outside; a release module keeps its table to itself.
		module.exportTable = module.tableMin != null && options.developmentMetadata != false;
		WasmModulePipeline.publishCommonMetadata(module, options, lowered.source, patchChanged, tableSlots, contract,
			targetCache);
		var init = WasmModuleSupport.hasFunction(program, "__init") ? functions.get("__init") : null;
		var startInit:Null<Array<WasmInstruction>> = staticDataInit;
		if (reflectionTable != null)
			startInit = (startInit == null ? [] : startInit).concat(reflectionTable.init);
		var stringPoolInit = gcContext.finalizeStringPool();
		if (stringPoolInit != null)
			startInit = (startInit == null ? [] : startInit).concat(stringPoolInit);
		module.start = startInit == null ? init : addGcStartFunction(module, startInit, init);
		WasmModulePipeline.addStandardExports(module, functions, preferredEntry, exportedFunctions, exportAdapters,
			" GC");
		// Nothing patches a release module, so its class structs may drop what nobody reads. That depends on the whole
		// program, so the unit cache first stores the bodies as lowered, and reads back those it holds: a cached body then
		// depends neither on what is elided nor on the passes after it.
		var release = options.developmentMetadata == false;
		if (release) {
			if (unitCache != null)
				unitCache.finalize(module);
			WasmGcHeaderElision.run(module, program, plan);
		}
		var compiled = WasmModulePipeline.finalizeAndEncode(module, options, deferredCompaction,
			release ? null : unitCache, plan.runtimeTypeIds, "wasm-gc",
			new WasmGcModuleStages(release, plan.arrayWrapperTypeIndex, plan.bytesTypeIndex,
			plan.managedBytesTypeIndex, options.wasmGcAllocationCount == true));
		return {
			artifact: compiled.artifact,
			runtimeTypeIds: compiled.runtimeTypeIds,
			reusedFunctions: unitCache == null ? 0 : unitCache.reusedFunctions
		};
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
		var blob = std.bytes.Bytes.alloc(staticData.end);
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

	@:allow(compiler.backend.wasm.gc.WasmGcTargetIr)
	static function validateGcSubset(program:IrProgram, reachable:compiler.core.Symbol.SymbolMap<Bool>,
			preferredEntry:String, usedNatives:Map<String, Bool>, usedCNatives:SymbolMap<Bool>,
			?cache:compiler.backend.wasm.WasmTargetCache, checking:Bool = false):Void {
		var directCNatives = usedCNatives.isEmpty() ? usedCNatives : WasmModuleSupport.reachableCNatives(program,
			reachable);
		for (native in program.natives)
			if (usedNatives.exists(native.name) && !isSupportedGcNative(program, native.name)) {
				throw new InternalError('Wasm GC lowering does not support runtime native "${native.name}" yet');
			}
		for (native in program.cNatives)
			if (hasSymbol(usedCNatives, native.name)) {
				if (hasSymbol(directCNatives, native.name) && isGcPointerRelease(program, native))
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
		var subsetMemo = cache == null ? null : cache.validatedSubset;
		if (subsetMemo != null) {
			var d = new compiler.core.WideDigest();
			d.int(program.functions.length);
			for (fn in program.functions)
				d.string(fn.name);
			d.int(program.natives.length);
			for (native in program.natives) {
				d.string(native.name);
				d.string(native.symbol);
			}
			d.int(program.cNatives.length);
			for (native in program.cNatives)
				d.string(native.name);
			d.finish();
			subsetMemo.begin(compiler.backend.wasm.WasmTargetCache.digestKey(d), checking);
		}
		var declaredFunctions:Null<SymbolMap<Bool>> = null,
			declaredCNatives:Null<SymbolMap<Bool>> = null,
			bodyGraph:Null<IrBodyGraph> = null;
		for (fn in program.functions) {
			if (!reachable.exists(fn.symbol.symbolId()) || (fn.name == "__entry" && preferredEntry != "__entry"))
				continue;
			if (subsetMemo != null && subsetMemo.find(fn) != null)
				continue;
			if (declaredFunctions == null) {
				declaredFunctions = new SymbolMap<Bool>();
				for (decl in program.functions)
					declaredFunctions.set(decl.symbol.symbolId(), true);
				declaredCNatives = new SymbolMap<Bool>();
				for (native in program.cNatives)
					declaredCNatives.set(SymbolTable.intern(native.name), true);
			}
			if (bodyGraph == null)
				bodyGraph = new IrBodyGraph();
			var fns = declaredFunctions, cnats = declaredCNatives;
			if (fns == null || cnats == null)
				throw new InternalError("Missing GC subset declaration tables");
			var body = fn.encodedBody(), graph = bodyGraph.reset(body);
			for (id in graph.order) {
				var block = body.blockIndex(id), row = body.firstRow(block);
				while (row >= 0) {
					if (!body.opcode(row).isTerminator() && !supportedRow(program, body, row, fns, cnats))
						throw new InternalError('Wasm GC lowering does not support ${body.opcode(row).name()} '
							+ '${rowTarget(body, row)}in "${fn.name}" yet');
					row = body.nextRow(row);
				}
			}
			if (subsetMemo != null)
				subsetMemo.keep(fn, fn);
		}
	}

	/** Whether the Wasm GC lowering carries out `intrinsic` itself: the checks and the word and lane transports, not frame storage. */
	static function isGcIntrinsic(intrinsic:IrIntrinsic):Bool
		return switch intrinsic {
			case IrIntrinsic.LaneReferencePack, IrIntrinsic.LaneReferenceUnpack,
				IrIntrinsic.WasmScalarReturn, IrIntrinsic.WasmScalarRethrow: true;
			default: false;
		};

	/** Whether the Wasm GC lowering handles row `row` of `body`. */
	static function supportedRow(program:IrProgram, body:IrBody, row:Int, declaredFunctions:SymbolMap<Bool>,
			declaredCNatives:SymbolMap<Bool>):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi | IrOpcode.ConstVoid | IrOpcode.ConstInt | IrOpcode.ConstInt64 | IrOpcode.ConstFloat
				| IrOpcode.ConstBool
				| IrOpcode.ConstNull | IrOpcode.TypeValue | IrOpcode.GlobalGet | IrOpcode.TypeDescriptor
				| IrOpcode.GlobalSet
				| IrOpcode.Add | IrOpcode.Sub | IrOpcode.Mul | IrOpcode.Div | IrOpcode.Mod | IrOpcode.BitAnd
				| IrOpcode.BitXor
				| IrOpcode.BitOr | IrOpcode.ShiftLeft | IrOpcode.ShiftRight | IrOpcode.UnsignedShiftRight
				| IrOpcode.Less
				| IrOpcode.LessEqual | IrOpcode.Equal | IrOpcode.NewObject | IrOpcode.NewArray | IrOpcode.ValueInit
				| IrOpcode.FieldGet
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
				| IrOpcode.ToVirtual | IrOpcode.Upcast | IrOpcode.ExactCast | IrOpcode.ClassId
				| IrOpcode.ExactTypeTest | IrOpcode.NullCheck | IrOpcode.Select | IrOpcode.FloatUnary
				| IrOpcode.RefEqual | IrOpcode.BitCast | IrOpcode.StringLength | IrOpcode.StringByteAt:
				true;
			case IrOpcode.Call:
				var sym = body.symbol(row);
				isGcIntrinsic(sym.intrinsic()) || declaredFunctions.exists(sym.symbolId())
					|| isSupportedGcNative(program, sym.name);
			case IrOpcode.CNativeCall:
				declaredCNatives.exists(body.symbol(row).symbolId());
			case IrOpcode.StaticClosure:
				var sym = body.symbol(row);
				declaredFunctions.exists(sym.symbolId()) || isSupportedGcNative(program, sym.name);
			case IrOpcode.InstanceClosure:
				var receiver = body.valueType(body.operand(row, 0));
				declaredFunctions.exists(body.symbol(row).symbolId())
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
		var locals:Array<WasmLocal> = [], nextLocal = 2, allocateLocal:(WasmValueType) -> Int = type -> {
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
				var locals:Array<WasmLocal> = [], next = 2, allocate:(WasmValueType) -> Int = type -> {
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
			var nameLocals:Array<WasmLocal> = [], nextName = 1, allocateName:(WasmValueType) -> Int = type -> {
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
		if (context.enumStringDescriptors != null && context.enumStringDescriptors.hasPayload) {
			var concatLocals:Array<WasmLocal> = [],
				concatNext = 2,
				allocateConcat:(WasmValueType) -> Int = type -> {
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
		var locals:Array<WasmLocal> = [], nextLocal = 1, allocateLocal:(WasmValueType) -> Int = type -> {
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

	static function addGcWalkRecordFunctions(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			program:IrProgram, used:Map<String, Bool>):Void {
		for (native in program.natives)
			if (used.exists(native.name)) {
				var walkOperation = RuntimeType.walkOperation(native.symbol);
				if (walkOperation != null)
					functions.set(native.name, WasmGcWalkRecords.add(module, plan, native.name, walkOperation));
			}
	}

	/** The runtime natives the host provides. Imports take the first function indices, so these come before any function. */
	static function addGcRuntimeImports(module:WasmModule, functions:Map<String, Int>, program:IrProgram,
			used:Map<String, Bool>, hostStacks:Bool):Void {
		for (native in program.natives)
			if (used.exists(native.name) && WasmRuntimeSupport.isHostRuntimeImport(native.symbol, hostStacks))
				functions.set(native.name, WasmRuntimeSupport.addHostRuntimeImport(module, native));
	}

	static function addGcRuntimeNativeFunctions(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			representation:WasmGcRepresentation,
			program:IrProgram, used:Map<String, Bool>, hostStacks:Bool):Void {
		// Without CompileOptions.wasmHostStacks a stack has no bytes, and the module imports nothing for it.
		for (native in program.natives)
			if (used.exists(native.name) && !hostStacks && WasmRuntimeSupport.isHostStackNative(native.symbol))
				functions.set(native.name,
					WasmRuntimeSupport.defineHostStackStub(module, native.name,
					plan.wasmFunctionType(native.arguments, native.result)));
		// Every check calls `std.RuntimeError.raise` itself (ADR 0033): the runtime keeps nothing.
		for (native in program.natives)
			if (used.exists(native.name) && native.symbol == "__runtime_error_install")
				functions.set(native.name,
					WasmRuntimeSupport.defineRuntimeErrorInstallStub(module, native.name,
					plan.wasmFunctionType(native.arguments, native.result)));
		for (native in program.natives)
			if (used.exists(native.name) && native.symbol == WasmModuleSupport.IDENTITY_HASH)
				functions.set(native.name, addIdentityHash(module, plan, native));
		for (native in program.natives)
			if (used.exists(native.name) && native.symbol == "__math_fmod")
				functions.set(native.name,
					WasmRuntimeSupport.defineFmodFunction(module, native.name,
					plan.wasmFunctionType(native.arguments, native.result)));
		// Loops over both strings: one function each, which every call site calls.
		for (native in program.natives)
			if (used.exists(native.name) && WasmGcStrings.isSearch(native.symbol))
				functions.set(native.name, WasmGcStrings.addSearch(module, plan, native));
		// Inline runtime calls also need real functions when their addresses escape.
		// Keep aliases under their declared names while lowering their ABI symbols.
		var addressed = new SymbolMap<Bool>();
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.StaticClosure)
					addressed.set(body.symbol(row).symbolId(), true);
		}
		for (native in program.natives)
			if (used.exists(native.name)
				&& !functions.exists(native.name)
				&& (hasSymbol(addressed, native.name)
				|| isOutlinedGcNative(native.symbol)
				|| native.name == "__math_min"
				|| native.name == "__math_max")) {
				var functionType = plan.wasmFunctionType(native.arguments, native.result),
					locals:Array<WasmLocal> = [],
					nextLocal = native.arguments.length,
					allocateLocal:(WasmValueType) -> Int = type -> {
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

	/** The shared functions that move bytes across the host boundary, for a program that crosses it. */
	static function registerBoundaryFunctions(gc:WasmGcContext, module:WasmModule, program:IrProgram,
			usedNatives:Map<String, Bool>, usedCNatives:SymbolMap<Bool>, scratch:Bool, linearResults:Bool):Void {
		// A C call that moves no bytes leaves the module without linear memory, which these functions need.
		var toLinear = scratch,
			fromLinear = scratch
				|| linearResults && program.cNatives.any(native -> hasSymbol(usedCNatives, native.name)),
			cStrings = program.cNatives.any(native -> hasSymbol(usedCNatives, native.name)
				&& native.result.match(Bytes));
		for (native in program.natives)
			if (usedNatives.exists(native.name))
				switch native.symbol {
					case "structToLinear":
						toLinear = true;
					case "structFromLinear", "structCopyPointer":
						fromLinear = true;
					case "structGetUtf8":
						fromLinear = true;
						cStrings = true;
					default:
				}
		WasmGcBoundaryCopy.register(gc, module, toLinear, fromLinear);
		if (cStrings)
			gc.functions.set("__haxeon_cstring_length", WasmCStringLength.findOrAdd(module));
	}

	/** Runtime natives emitted as shared module functions instead of inlined at every call site. */
	@:allow(compiler.backend.wasm.gc.WasmGcRepresentation)
	static function isOutlinedGcNative(symbol:String):Bool {
		return switch (symbol) {
			case "__string_concat", "__string_equal", "__string_hash", "__string_byte_slice",
				"__bytes_of_string", "__bytes_to_string",
				"__bytes_try_blit", "__bytes_set_utf8",
				"__dynamic_equal", "__dynamic_object_type_id", "fun_compare", "__std_int_dynamic":
				true;
			default:
				false;
		};
	}

	/**
	 * `runtime.IdentityHash.of`: an object's hash is in its header (`WasmGcTypePlan.IDENTITY_HASH_FIELD`), given the first
	 * time it is asked for from a counter, mixed so consecutive objects spread over a table, with its low bit set so it is
	 * never the 0 of an object not hashed yet. A value that is not an object hashes to 0.
	 */
	static function addIdentityHash(module:WasmModule, plan:WasmGcTypePlan, native:compiler.ir.Ir.IrNative):Int {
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

	/** Whether the Wasm GC runtime implements the native with runtime symbol `name` (checked against std's declarations). */
	public static function isSupportedGcRuntimeNative(name:String):Bool {
		// The type tests' class id is lowered at its call (WasmFunctionLower).
		if (name == compiler.ir.passes.objects.IrClassTypeTests.CLASS_ID
			|| name == compiler.ir.IrRuntimeFailure.NAME)
			return true;
		if (name == "__value_iterator_new" || name == "__value_iterator_array" || name == "__value_iterator_advance")
			return true;
		if (WasmGcValueArrays.supports(name) || WasmFunctionLower.isInt64Native(name))
			return true;
		if (RuntimeType.walkOperation(name) != null || IrArrayNatives.parse(name) != null
			|| WasmGcDynamicArrays.isOperation(name)
			|| WasmRuntimeSupport.isHostRuntimeImport(name, true)
			|| WasmRuntimeSupport.scalarMathExpression(name, 0, 1) != null)
			return true;
		return switch name {
			case "__math_fmod",
				"__box_sized_i8", "__box_sized_u8", "__box_sized_i16", "__box_sized_u16", "__box_sized_u32",
				"__box_sized_u64",
				"__std_int_dynamic", "__std_string", "__std_is_of_type", "__std_is_exact_type",
				"__exception_matches",
				"__closure_is_of_type", "__reflect_is_object", "__dynamic_equal", "__dynamic_object_type_id",
				"fun_compare", "__reflect_is_function",
				"__reflect_is_enum", "__haxeon_varargs_call", "__reflect_object_field", "__reflect_object_set_field",
				"__reflect_object_field_count",
				"__reflect_object_field_name", "__reflect_object_delete_field",
				"__float_to_f32_bits", "__f32_bits_to_float",
				"__bytes_alloc", "__bytes_of_string", "__string_byte_slice",
				"__string_byte_find",
				"__string_byte_find_last", "__string_byte_matches_at",
				"__bytes_set_utf8", "__bytes_length",
				"__bytes_get", "__bytes_try_set",
				"__bytes_try_blit", "getI8", "setI8",
				"getU8", "setU8", "getI16", "setI16", "getU16", "setU16", "getI32", "setI32", "getI64", "setI64",
				"getF32", "setF32", "getF64", "setF64",
				"__bytes_view", "__bytes_to_string",
				"structCopy", "structCopyPointer",
				"structSetBorrowedBytes", "structUtf8Copy", "structSetUtf8", "structSlice", "structStorage",
				"structGetRoots", "structSetRoots", "structFromLinear",
				"structToLinear", "nativePointerFromAddress", "nativeCallbackFromIndex", "nativeCallbackIndex",
				"nativeCallbackPointer",
				"structGetPointer", "structGetUtf8",
				"native_pointer_close", "native_pointer_is_closed", "native_pointer_owned_from_slot",
				"__string_concat", "__string_equal", "__string_hash",
				"__wasm_memory_load_i32", "__runtime_ascii_string", "__runtime_set_ascii",
				"__runtime_error_install", WasmModuleSupport.IDENTITY_HASH: true;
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
					catch (error:Exception)
						throw new InternalError('Wasm GC C native "${native.name}" value argument $index is unsupported: $error');
				case BytesInput(lengthArgument):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| lengthArgument < 0
						|| lengthArgument >= native.arguments.length
						|| !compiler.ir.IrVerifier.validByteInputCount(native.arguments[lengthArgument]))
						throw new InternalError('Wasm GC C native "${native.name}" requires byte input with an integer length');
				case BytesInputOutput(lengthArgument):
					if ((switch (native.arguments[index]) {
						case ManagedBytes: false;
						default: true;
					})
						|| lengthArgument < 0
						|| lengthArgument >= native.arguments.length
						|| !compiler.ir.IrVerifier.validByteInputCount(native.arguments[lengthArgument]))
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
			case Abstract(sym)
				if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER && native.pointerLength == null
				&& (native.pointerOwnership == "borrowed"
				|| (native.pointerOwnership == "owned" && native.pointerRelease != null))):
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER):
				throw new InternalError('Wasm GC C native "${native.name}" requires borrowed or releasable owned opaque pointer metadata');
			case _:
				throw new InternalError('Wasm GC C native "${native.name}" has unsupported result type ${compiler.ir.IrTypeIdentity.text(native.result)}');
		}
	}

	static function validateGcPointerLength(pointer:IrCNative, length:IrCNative):Void {
		if ((switch (length.result) {
			case I32: false;
			default: true;
		}) || pointer.arguments.length != length.arguments.length)
			throw new InternalError('Wasm GC C native "${pointer.name}" has an incompatible byte-result length import');
		for (index in 0...pointer.arguments.length)
			if (!runtime.EnumOf.enumEq(pointer.arguments[index], length.arguments[index])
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
			case ManagedBytes: true;
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER): true;
			case _: false;
		};

	static function gcCNativeValueType(type:IrType):WasmValueType
		return switch type {
			case I32, Bool, Bytes, ManagedBytes, RawPtr: I32;
			case I64: I64;
			case F32: F32;
			case F64: F64;
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER
				|| sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK): I32;
			case _: throw new InternalError('Wasm GC C ABI supports scalar arguments only, got ${compiler.ir.IrTypeIdentity.text(type)}');
		};

	static function addGcCNativeImports(module:WasmModule, functions:Map<String, Int>, program:IrProgram,
			used:SymbolMap<Bool>):Void {
		for (native in program.cNatives) {
			if (!hasSymbol(used, native.name) || WasmBuiltinRuntime.isBuiltinLibrary(native.library))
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

	static function findOrAddHostImport(module:WasmModule, importModule:String, importName:String,
			type:WasmFunctionType):Int {
		for (index in 0...module.imports.length) {
			var imported = module.imports[index];
			if (imported.module == importModule && imported.name == importName)
				return index;
		}
		return module.addImport(importModule, importName, type);
	}

	/**
	 * Explicit host-allocated FFI scratch bump allocator for host-managed linear memory (contract v2 / imported memory
	 * without a fixed guest partition). Keeps a reusable 64 KiB chunk allocated via `haxeon_runtime.native_alloc` for the
	 * fast path and chains spilled or oversized chunks with a 16-byte intrusive header (`prevChunk`, `prevEnd`) so
	 * re-entrant callbacks and large uploads never corrupt active arguments or host heap allocations.
	 */
	static function addGcHostScratchAllocator(module:WasmModule, scratchChunk:Int, scratchTop:Int, scratchEnd:Int,
			nativeAllocImport:Int):Int {
		var body:Array<WasmInstruction> = [
			// Guard negative or huge sizes before adding alignment/header overhead.
			LocalGet(0),
			I32Const(0x7FFF0000),
			I32LtU,
			I32Eqz,
			If(null),
			Unreachable,
			End,
			// Fast path: bump within the active host-allocated scratch chunk.
			GlobalGet(scratchChunk),
			If(null),
			GlobalGet(scratchTop),
			LocalGet(1),
			I32Const(1),
			I32Sub,
			I32Add,
			I32Const(0),
			LocalGet(1),
			I32Sub,
			I32And,
			LocalSet(2),
			GlobalGet(scratchTop),
			LocalGet(2),
			I32LeU,
			If(null),
			LocalGet(2),
			LocalGet(0),
			I32Add,
			LocalSet(3),
			LocalGet(2),
			LocalGet(3),
			I32LeU,
			LocalGet(3),
			GlobalGet(scratchEnd),
			I32LeU,
			I32And,
			If(null),
			LocalGet(3),
			GlobalSet(scratchTop),
			LocalGet(2),
			Return,
			End,
			End,
			End,
			// Slow path: allocate a fresh chunk (at least 64 KiB, rounded up to 8 bytes) from the host.
			I32Const(16),
			LocalGet(0),
			I32Add,
			LocalGet(1),
			I32Add,
			I32Const(1),
			I32Sub,
			I32Const(7),
			I32Add,
			I32Const(-8),
			I32And,
			LocalSet(4),
			LocalGet(4),
			I32Const(65536),
			I32LtU,
			If(null),
			I32Const(65536),
			LocalSet(4),
			End,
			LocalGet(4),
			Call(nativeAllocImport),
			LocalTee(5),
			I32Eqz,
			If(null),
			Unreachable,
			End,
			LocalGet(5),
			GlobalGet(scratchChunk),
			I32Store(0),
			LocalGet(5),
			GlobalGet(scratchEnd),
			I32Store(4),
			LocalGet(5),
			GlobalSet(scratchChunk),
			LocalGet(5),
			LocalGet(4),
			I32Add,
			GlobalSet(scratchEnd),
			LocalGet(5),
			I32Const(16),
			I32Add,
			LocalGet(1),
			I32Const(1),
			I32Sub,
			I32Add,
			I32Const(0),
			LocalGet(1),
			I32Sub,
			I32And,
			LocalSet(2),
			LocalGet(2),
			LocalGet(0),
			I32Add,
			GlobalSet(scratchTop),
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

	/**
	 * Restores the host-allocated FFI scratch stack to `(savedChunk, savedTop)`, freeing any spilled or oversized chunks
	 * via `haxeon_runtime.native_free` while keeping one 64 KiB base chunk warm for subsequent calls.
	 */
	static function addGcHostScratchRestorer(module:WasmModule, scratchChunk:Int, scratchTop:Int, scratchEnd:Int,
			nativeFreeImport:Int):Int {
		var body:Array<WasmInstruction> = [
			Block(null),
			Loop(null),
			GlobalGet(scratchChunk),
			LocalTee(2),
			LocalGet(0),
			I32Eq,
			BrIf(1),
			LocalGet(2),
			I32Load(0),
			LocalSet(3),
			LocalGet(2),
			I32Load(4),
			LocalSet(4),
			LocalGet(0),
			I32Eqz,
			LocalGet(3),
			I32Eqz,
			I32And,
			GlobalGet(scratchEnd),
			LocalGet(2),
			I32Sub,
			I32Const(65536),
			I32LeU,
			I32And,
			If(null),
			LocalGet(2),
			I32Const(16),
			I32Add,
			GlobalSet(scratchTop),
			Return,
			End,
			LocalGet(3),
			GlobalSet(scratchChunk),
			LocalGet(4),
			GlobalSet(scratchEnd),
			LocalGet(2),
			Call(nativeFreeImport),
			Br(0),
			End,
			End,
			LocalGet(1),
			GlobalSet(scratchTop),
			Return
		];
		var type:WasmFunctionType = {parameters: [I32, I32], results: []};
		return module.addFunction(new WasmFunction("__haxeon_gc_ffi_scratch_restore", type, [
			{type: I32},
			{type: I32},
			{type: I32}
		], body));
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
		if (isSupportedGcRuntimeNative(name))
			return true;
		for (native in program.natives)
			if (native.name == name)
				return native.symbol == compiler.ir.passes.scalars.IrScalarClosures.RECEIVER_QUERY
					|| isSupportedGcRuntimeNative(native.symbol)
					|| WasmModuleSupport.hostCNative(program, native.name) != null;
		return false;
	}

	@:allow(compiler.backend.wasm.gc.WasmGcTargetIr)
	static function reachableGcCNatives(program:IrProgram,
			reachable:SymbolMap<Bool>):SymbolMap<Bool> {
		var result = WasmModuleSupport.reachableCNatives(program, reachable);
		for (native in program.cNatives)
			if (hasSymbol(result, native.name)) {
				if ((switch (native.result) {
					case ManagedBytes: true;
					default: false;
				}) && native.pointerLength != null) {
					result.set(SymbolTable.intern(requiredCNativeBySymbol(program, native.pointerLength).name), true);
					if (native.pointerOwnership == "owned" && native.pointerRelease != null)
						result.set(SymbolTable.intern(requiredCNativeBySymbol(program, native.pointerRelease).name),
							true);
				} else if (WasmModuleSupport.isGcNativePointerType(native.result)
					&& native.pointerOwnership == "owned"
					&& native.pointerRelease != null)
					result.set(SymbolTable.intern(requiredCNativeBySymbol(program, native.pointerRelease).name), true);
			}
		for (symbol in gcPointerReleaseSymbols(program, reachable).keys())
			result.set(SymbolTable.intern(requiredCNativeBySymbol(program, symbol.name()).name), true);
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

	/**
	 * The closure types the reached functions call and make. Only those: the type plan holds the types of the reached
	 * functions alone, and an unreached one is not emitted.
	 */
	static function collectGcClosureTypes(module:WasmModule, plan:WasmGcTypePlan, program:IrProgram,
			reachable:SymbolMap<Bool>):Map<Int, WasmClosureTypes> {
		var result:Map<Int, WasmClosureTypes> = [];
		for (fn in program.functions) {
			if (!reachable.exists(fn.symbol.symbolId()))
				continue;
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
			closureTypes:Map<Int, WasmClosureTypes>, closureType:IrType,
			includeInstance:Bool):Void {
		var key = IrTypeIds.id(closureType),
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
				throw new InternalError('Wasm GC closure signature ${compiler.ir.IrTypeIdentity.text(closureType)} has conflicting instance call types');
		}
	}

	static function addGcClosureThunks(module:WasmModule, plan:WasmGcTypePlan, functions:Map<String, Int>,
			program:IrProgram,
			reachable:SymbolMap<Bool>):Void {
		var targets = new SymbolMap<Bool>();
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.InstanceClosure)
						targets.set(body.symbol(row).symbolId(), true);
			}
		var names = [for (id in targets.keys()) id.name()];
		std.Comparison.sort(names);
		for (targetName in names) {
			var target = findFunction(program, targetName);
			if (target == null || target.arguments.length == 0)
				throw new InternalError('Wasm GC instance closure target "$targetName" has no receiver parameter');
			var receiverType:Null<String> = switch target.arguments[0].type {
				case Obj(nameSym): var name = nameSym.name();
					name;
				case Dyn | Virtual(_) | Structure(_): null;
				default: throw new InternalError('Wasm GC instance closure target "$targetName" has unsupported receiver type ${compiler.ir.IrTypeIdentity.text(target.arguments[0].type)}');
			}, thunkName = gcClosureThunkName(targetName), functionIndex = functions.get(targetName);
			if (functionIndex == null)
				throw new InternalError('Wasm GC instance closure target "$targetName" is not reachable');
			if (functions.exists(thunkName))
				throw new InternalError('Wasm GC closure thunk name collides with function "$thunkName"');
			var targetId = compiler.core.Symbol.SymbolTable.known(targetName),
				scalar = targetId.isNone() ? null : plan.scalarSignatures.get(targetId),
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

	static function gcPointerReleaseSymbols(program:IrProgram,
			reachable:SymbolMap<Bool>):SymbolMap<Bool> {
		var result = new SymbolMap<Bool>(),
			usedCNatives = WasmModuleSupport.reachableCNatives(program, reachable);
		for (native in program.cNatives) {
			var release = native.pointerRelease;
			if (hasSymbol(usedCNatives, native.name)
				&& native.pointerOwnership == "owned"
				&& release != null
				&& ((WasmModuleSupport.isGcNativePointerType(native.result) && native.pointerLength == null)
				|| ((switch (native.result) {
					case ManagedBytes: true;
					default: false;
				}) && native.pointerLength != null)))
					result.set(SymbolTable.intern(release), true);
		}
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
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
							result.set(SymbolTable.intern(release), true);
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

	static function gcPointerReleaseFunctionIndices(program:IrProgram, reachable:SymbolMap<Bool>,
			functions:Map<String, Int>):SymbolMap<Int> {
		var result = new SymbolMap<Int>(),
			symbols = [for (id in gcPointerReleaseSymbols(program, reachable).keys()) id.name()];
		std.Comparison.sort(symbols);
		for (symbol in symbols) {
			var release = requiredCNativeBySymbol(program, symbol),
				functionIndex = functions.get(release.name);
			if (functionIndex == null)
				throw new InternalError('Wasm GC has no imported release function "$symbol"');
			result.set(SymbolTable.intern(symbol), functionIndex);
		}
		return result;
	}

	static inline function hasSymbol(set:SymbolMap<Bool>, name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && set.exists(id);
	}
}

/** Wasm GC's own passes over the finished module (`WasmModulePipeline.finalizeAndEncode`). */
private class WasmGcModuleStages implements WasmModuleStages {
	final release:Bool;
	final arrayWrapper:Int;
	final bytesType:Int;
	final managedBytesType:Int;
	final countAllocations:Bool;

	public function new(release:Bool, arrayWrapper:Int, bytesType:Int, managedBytesType:Int,
			countAllocations:Bool) {
		this.release = release;
		this.arrayWrapper = arrayWrapper;
		this.bytesType = bytesType;
		this.managedBytesType = managedBytesType;
		this.countAllocations = countAllocations;
	}

	public function afterCompaction(module:WasmModule):Void {
		if (release)
			WasmGcArrayStorageHoisting.run(module, arrayWrapper, bytesType, managedBytesType);
	}

	public function afterExceptionLowering(module:WasmModule):Void {
		// Sealing reads every struct write, so it follows the passes that fold writes into `struct.new`.
		if (release)
			WasmGcTypeSealing.run(module);
		if (countAllocations)
			instrumentAllocations(module);
	}

	static function instrumentAllocations(module:WasmModule):Void {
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
}

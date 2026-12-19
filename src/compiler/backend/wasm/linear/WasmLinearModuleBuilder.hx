package compiler.backend.wasm.linear;

import compiler.ir.IrTypeTools;
import compiler.core.InternalError;
import compiler.backend.Backend.BackendOptions;
import compiler.backend.MemoryContract.MemoryContract;
import compiler.backend.MemoryContract.MemoryContractCodec;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.lower.WasmFunctionLower;
import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmOpportunityCensus;
import compiler.backend.wasm.gc.WasmGcRoots;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmStringPool;
import compiler.backend.wasm.incremental.WasmPatch;
import compiler.backend.wasm.lower.WasmFuelMetering;
import compiler.backend.wasm.runtime.WasmRuntimeLinker;
import compiler.backend.wasm.runtime.WasmRuntimeNeutralProfile;
import compiler.backend.wasm.linear.WasmLinearRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmRepresentationSet;
import compiler.backend.wasm.WasmTarget.WasmTargetConfig;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.linear.WasmLinearAllocator;
import compiler.backend.wasm.linear.WasmLinearContext;
import compiler.backend.wasm.linear.WasmLinearContext.WasmLinearContextState;
import compiler.backend.wasm.linear.WasmLinearGc;
import compiler.backend.wasm.linear.WasmLinearRuntime;
import compiler.ir.IrOpcode;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrEnum;
import compiler.backend.wasm.incremental.WasmUnitCache;
import compiler.backend.wasm.lower.WasmExceptionLowering;
import compiler.backend.wasm.lower.WasmOptimizer;
import compiler.backend.wasm.runtime.WasmBuiltinRuntime;
import compiler.backend.wasm.runtime.WasmReflectionTable;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.backend.wasm.runtime.WasmTypedInterfaceTables;

/** Emits a complete Linear32 Wasm module from the IR its target layer left (`WasmLinearTargetIr`); it rewrites no IR. */
class WasmLinearModuleBuilder {
	final program:IrProgram;
	final logicalProgram:IrProgram;
	final enumDeclarations:Array<IrEnum>;
	final options:BackendOptions;
	final patchChanged:Null<Array<String>>;
	final target:WasmTargetConfig;
	final module:WasmModule;
	final runtimeTypeIds:compiler.backend.wasm.WasmTypeIdPlan;

	var importMemory = false;
	var contract:Null<MemoryContract>;
	var exportedFunctions:Array<String> = [];
	final boundaryExportNames:Array<String>;
	final boundaryExportAdapters:Map<String, String>;
	final preferredEntry:String;
	final reachable:compiler.core.Symbol.SymbolMap<Bool>;
	var stringifiableEnums:Map<String, Bool> = [];
	final usedCNatives:compiler.core.Symbol.SymbolMap<Bool>;
	final usedNatives:Map<String, Bool>;
	final layout:WasmLayout;
	var strings:Map<String, Int> = [];
	var stringPool:Null<WasmStringPool>;
	var stringPoolBytesAddr:Int = 0;
	var stringPoolOffsetsAddr:Int = 0;
	var stringPoolCacheAddr:Int = 0;
	var stringPoolArenaCursor:Int = -1;
	var stringPoolNarrow:Bool = false;
	var stringPoolAllAscii:Bool = true;
	var rootBase = 0;
	var rootTop = 0;
	var rootFrameTop = 0;
	var rootLimit = 0;
	var heapStart = 0;
	var heapState = 0;
	var reflectionTable = 0;
	var reflectionCount = 0;
	var reflectionBytes:Null<haxe.io.Bytes>;
	var markStackTop = 0;
	var rootGlobals:Array<Int> = [];
	var functions:Map<String, Int> = [];
	var globals:Map<String, Int> = [];
	var linear:Null<WasmLinearContext>;
	var allocator = 0;
	var methods:Map<String, String> = [];
	var fuelImport = -1;
	var staticDataAddresses:Map<String, Int> = [];
	var staticClosureDescriptors:Map<String, Int> = [];
	var staticClosureRecords:Map<String, {name:String, bytes:haxe.io.Bytes}> = [];
	var closureTypes:Map<Int, WasmClosureTypes> = [];
	var representation:Null<WasmRepresentationSet>;
	var tableSlots:Map<String, Int> = [];
	var exceptionTag:Null<Int>;
	var runtimeNeutral = false;
	var hasHaxeExceptions = false;
	var pendingExceptionFlag:Null<Int>;
	var pendingExceptionValue:Null<Int>;
	var fuelChargeFunction:Null<Int>;
	/** The runtime-neutral export a host reads after a trap; fuel does not meter it. */
	var pendingExport = -1;
	final closureAdapters:WasmLinearClosureAdapters;
	final scalarAbi:WasmScalarAbi;
	final unitStore:Null<compiler.query.StoredBackendUnits>;
	var unitCache:Null<WasmUnitCache>;
	final deferredCompaction:Map<Int, Bool> = [];

	function new(lowered:WasmLinearTargetIr, options:BackendOptions, patchChanged:Null<Array<String>>,
			target:WasmTargetConfig, unitStore:Null<compiler.query.StoredBackendUnits>) {
		program = lowered.program;
		logicalProgram = lowered.logical;
		enumDeclarations = lowered.enumDeclarations;
		this.options = options;
		this.patchChanged = patchChanged;
		this.target = target;
		this.unitStore = unitStore;
		boundaryExportNames = lowered.exports;
		boundaryExportAdapters = lowered.exportAdapters;
		closureAdapters = lowered.closureAdapters;
		scalarAbi = lowered.scalarAbi;
		preferredEntry = lowered.preferredEntry;
		reachable = lowered.reachable;
		usedNatives = lowered.usedNatives;
		usedCNatives = lowered.usedCNatives;
		module = new WasmModule(target.debugNames ? "haxeon" : null);
		runtimeTypeIds = lowered.runtimeTypeIds;
		module.runtimeTypeIds = runtimeTypeIds;
		layout = new WasmLayout(program, logicalProgram, runtimeTypeIds);
	}

	/** Emits the module of `lowered`, the program as the target layer left it (`WasmLinearTargetIr`). */
	public static function compile(lowered:WasmLinearTargetIr, options:BackendOptions, patchChanged:Null<Array<String>>,
			target:WasmTargetConfig,
			?unitStore:compiler.query.StoredBackendUnits):compiler.backend.wasm.WasmCompilation
		return new WasmLinearModuleBuilder(lowered, options, patchChanged, target, unitStore).compileModule();

	function compileModule():compiler.backend.wasm.WasmCompilation {
		prepareModule();
		addImports();
		declareFunctions();
		buildRuntime();
		finishDeclarations();
		var store = unitStore;
		if (store != null) {
			var cacheStrings:Map<String, Int> = [for (k => v in strings) k => v];
			if (stringPool != null)
				for (k => id in stringPool.entriesMap())
					cacheStrings.set(k, -(id + 1));
			unitCache = new WasmUnitCache(store,
				WasmUnitCache.LINEAR_FORMAT, options, program, module, functions, globals,
				cacheStrings, methods, tableSlots, staticDataAddresses, closureTypes, [
					allocator,
					rootTop,
					rootFrameTop,
					rootLimit,
					exceptionTag == null ? -1 : exceptionTag,
					pendingExceptionFlag == null ? -1 : pendingExceptionFlag,
					pendingExceptionValue == null ? -1 : pendingExceptionValue,
					fuelChargeFunction == null ? -1 : fuelChargeFunction,
					hasHaxeExceptions ? 1 : 0
				]);
		}
		var gcRootMetadata = lowerFunctions();
		publishMetadata(gcRootMetadata);
		finalizeExports();
		WasmOptimizer.compactAndOptimizeModule(module, deferredCompaction);
		if (options.wasmLegacyExceptions != true)
			WasmExceptionLowering.lower(module);
		if (runtimeNeutral)
			WasmFuelMetering.instrument(module, requiredFuelFunction(), [pendingExport]);
		if (unitCache != null)
			unitCache.finalize(module);
		if (unitCache == null || unitCache.reusedFunctions == 0)
			WasmOptimizer.foldIdenticalFunctions(module);
		WasmOpportunityCensus.report(module, "wasm32", options.irCensus == true);
		if (unitCache == null || unitCache.reusedFunctions == 0)
			WasmOptimizer.coalesceDataSegments(module);
		var reused:Int = unitCache == null ? 0 : unitCache.reusedFunctions;
		return {
			artifact: {target: options.target, bytes: WasmEncoder.encode(module)},
			runtimeTypeIds: runtimeTypeIds,
			reusedFunctions: reused
		};
	}

	function prepareModule():Void {
		runtimeNeutral = options.wasmRuntimeNeutral == true;
		hasHaxeExceptions = WasmModuleSupport.hasExceptions(program);
		importMemory = options.importMemory == true;
		contract = options.memoryContract;
		var memoryBase = contract == null ? (options.memoryBase == null ? 0 : options.memoryBase) : contract.guestBase;
		exportedFunctions = boundaryExportNames;
		if (contract != null) {
			if (!importMemory)
				throw new InternalError("A Wasm memory contract requires imported memory");
			MemoryContractCodec.validate(contract);
		}
		if (memoryBase < 0 || (memoryBase & 7) != 0)
			throw new InternalError('Wasm memory base must be a non-negative 8-byte-aligned value, got $memoryBase');
		module.importMemory = importMemory;
		module.sharedMemory = options.sharedMemory == true;
		if (module.sharedMemory) {
			if (!importMemory || contract == null)
				throw new InternalError("Shared Wasm memory requires imported memory and a bounded contract");
			module.memoryMax = WasmModuleSupport.memoryPages(contract.memorySize);
		}
		stringifiableEnums = usedNatives.exists("__std_string") ? WasmModuleSupport.stringifiableEnums(program,
			reachable) : [];
		var enumStringDescriptors = new EnumStringDescriptors(program, stringifiableEnums, enumDeclarations);
		strings = [];
		var usage = WasmModuleSupport.collectProgramUsage(program, reachable),
			constructedObjects = usage.constructedObjects,
			constructedEnums = usage.constructedEnums,
			usedGlobals = usage.usedGlobals;
		var nextData = memoryBase + WasmLayout.STRING_DATA_OFFSET;
		var usesDynamicString = usedNatives.exists("__std_string"),
			usesDynamicArrays = WasmLinearDynamicArrays.uses(program, usedNatives),
			usesClassNames = usesDynamicString || usesDynamicArrays,
			reflectsClasses = usedNatives.exists("__type_class_create")
				|| usedNatives.exists("__type_class_create_empty"),
			liveNamedObjects:Null<Map<String, Bool>> = reflectsClasses ? null : constructedObjects;
		if (liveNamedObjects != null && usesDynamicArrays)
			for (type in WasmLinearDynamicArrays.viewedElementTypes(program, reachable))
				switch IrTypeTools.valueType(type) {
					case Obj(nameSym): var name = nameSym.name();
						liveNamedObjects.set(name, true);
					default:
				}
		for (value in ["null", "true", "false", "Object"]
			.concat(usesDynamicString ? WasmLinearStrings.dynamicStringConstants(program, enumStringDescriptors,
			liveNamedObjects) : [])
			.concat(WasmLinearDynamicArrays.runtimeStrings(program, liveNamedObjects, usedNatives, reachable)))
			if (!strings.exists(value)) {
				var bytes = WasmModuleSupport.stringBytes(value, runtimeTypeIds),
					offset = nextData;
				module.data.push({offset: offset, bytes: bytes, censusCategory: "strings"});
				strings.set(value, offset);
				nextData = WasmModuleSupport.align(offset + bytes.length, 8);
			}
		var pool = new WasmStringPool();
		var enumStrings = WasmLinearEnumStringTable.place(module, enumStringDescriptors, layout, pool, nextData);
		nextData = enumStrings.end;
		var classNames = usesClassNames ? WasmLinearStrings.placeClassNameTable(module, program, pool,
			nextData, liveNamedObjects) : {
				address: 0,
				count: 0,
				end: nextData
			};
		nextData = classNames.end;
		var arrayTypeNameSparse = WasmLinearDynamicArrays.placeSparseTypeNameTable(module, program, pool, nextData,
			liveNamedObjects, usedNatives, reachable);
		nextData = arrayTypeNameSparse.end;
		for (value in usage.constStrings)
			if (!strings.exists(value))
				pool.intern(value);
		stringPool = null;
		stringPoolBytesAddr = 0;
		stringPoolOffsetsAddr = 0;
		stringPoolCacheAddr = 0;
		stringPoolArenaCursor = -1;
		if (pool.count > 0) {
			var packed = pool.pack();
			stringPool = pool;
			stringPoolNarrow = packed.narrow;
			stringPoolAllAscii = packed.allAscii;
			if (packed.bytes.length > 0) {
				stringPoolBytesAddr = nextData;
				module.data.push({offset: stringPoolBytesAddr, bytes: packed.bytes, censusCategory: "strings"});
				nextData = WasmModuleSupport.align(stringPoolBytesAddr + packed.bytes.length, 4);
			}
			stringPoolOffsetsAddr = nextData;
			module.data.push({offset: stringPoolOffsetsAddr, bytes: packed.offsets, censusCategory: "strings"});
			nextData = WasmModuleSupport.align(stringPoolOffsetsAddr + packed.offsets.length, 4);
			stringPoolCacheAddr = nextData;
			nextData = WasmModuleSupport.align(stringPoolCacheAddr + packed.count * 4, 8);
			var poolArenaAddr = nextData;
			nextData = WasmModuleSupport.align(poolArenaAddr
				+ pool.linearMaterializedBytes(WasmLayout.STRING_DATA_OFFSET, 8), 8);
			stringPoolArenaCursor = module.globals.length;
			module.globals.push({type: I32, mutable: true, init: [I32Const(poolArenaAddr)]});
		}
		var liveTraceObjects:Null<Map<String, Bool>> = reflectsClasses ? null : constructedObjects,
			liveTraceEnums:Null<Map<String, Bool>> = reflectsClasses ? null : constructedEnums;
		var gcTrace = WasmLinearGc.placeTraceTable(module, program, layout, nextData, liveTraceObjects, liveTraceEnums);
		nextData = gcTrace.end;
		var staticData = WasmModuleSupport.placeStaticData(program, module, nextData, reachable);
		nextData = staticData.end;
		staticDataAddresses = staticData.addresses;
		staticClosureDescriptors = [];
		staticClosureRecords = [];
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var body = fn.encodedBody();
				for (row in body.rows())
					switch body.opcode(row) {
						case IrOpcode.StaticClosure:
							var name = body.symbol(row).name,
								type = body.valueType(body.output(row)),
								key = WasmLinearClosureAdapters.staticDescriptorKey(name, type);
							if (!staticClosureDescriptors.exists(key)) {
								var offset = WasmModuleSupport.align(nextData, 8),
									bytes = haxe.io.Bytes.alloc(WasmLayout.STATIC_CLOSURE_SIZE);
								bytes.setInt32(WasmLayout.STATIC_CLOSURE_SIGNATURE_OFFSET,
									closureAdapters.signatureId(type));
								module.data.push({
									offset: offset,
									bytes: bytes,
									censusCategory: "closure descriptors"
								});
								staticClosureDescriptors.set(key, offset);
								staticClosureRecords.set(key, {name: name, bytes: bytes});
								nextData = offset + WasmLayout.STATIC_CLOSURE_SIZE;
							}
						default:
					}
			}
		reflectionBytes = null;
		reflectionTable = 0;
		reflectionCount = 0;
		var reflectionSize = WasmReflectionTable.tableSize(program, runtimeTypeIds, usedNatives, reachable);
		if (reflectionSize > 0) {
			reflectionTable = WasmModuleSupport.align(nextData, 8);
			reflectionCount = Std.int(reflectionSize / WasmReflectionTable.ROW_SIZE);
			var bytes = haxe.io.Bytes.alloc(reflectionSize);
			reflectionBytes = bytes;
			module.data.push({offset: reflectionTable, bytes: bytes, censusCategory: "reflection"});
			nextData = reflectionTable + reflectionSize;
		}
		heapState = WasmModuleSupport.align(nextData, 8);
		nextData = heapState + WasmLayout.HEAP_STATE_SIZE;
		module.memoryMin = 1;
		module.exportMemory = !importMemory;
		rootBase = WasmModuleSupport.align(Std.int(Math.max(1024, nextData)), 8);
		var rootReserve = WasmLayout.ROOT_RESERVE;
		rootLimit = rootBase + rootReserve;
		heapStart = rootLimit;
		if (contract != null && heapStart > contract.guestLimit)
			throw new InternalError('Wasm guest layout exceeds memory contract guest limit ${contract.guestLimit}');
		module.memoryMin = contract == null
			? WasmModuleSupport.memoryPages(heapStart) : WasmModuleSupport.memoryPages(contract.memorySize);
		rootTop = module.globals.length;
		module.globals.push({type: I32, mutable: true, init: [I32Const(rootBase)]});
		rootFrameTop = module.globals.length;
		module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
		markStackTop = module.globals.length;
		module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
		// The C runtime's heap state starts empty, with the minimum collection budget.
		var state = haxe.io.Bytes.alloc(WasmLayout.HEAP_STATE_SIZE);
		state.setInt32(WasmLayout.HEAP_STATE_HEAP_START, heapStart);
		state.setInt32(WasmLayout.HEAP_STATE_HEAP_TOP, heapStart);
		state.setInt32(WasmLayout.HEAP_STATE_BUDGET, WasmLayout.GC_MIN_ALLOCATION_BUDGET);
		state.setInt32(WasmLayout.HEAP_STATE_FLAGS,
			(options.wasmGcStress == true ? WasmLayout.HEAP_FLAG_STRESS : 0)
			| (options.wasmMemoryStats == true ? WasmLayout.HEAP_FLAG_STATS : 0));
		module.data.push({offset: heapState, bytes: state, censusCategory: "runtime state"});
		globals = [];
		rootGlobals = [];
		for (field in program.staticFields) {
			if (!usedGlobals.exists(compiler.core.Symbol.SymbolTable.intern(field.name)))
				continue;
			globals.set(field.name, module.globals.length);
			module.globals.push({
				type: WasmModuleSupport.requireValueType(IrTypeTools.valueType(field.type)),
				mutable: true,
				init: WasmModuleSupport.zeroValue(IrTypeTools.valueType(field.type))
			});
			if (WasmTarget.isReference(IrTypeTools.valueType(field.type)))
				rootGlobals.push(WasmModuleSupport.requiredGlobal(globals, field.name));
		}
		for (key in WasmModuleSupport.nullaryEnumKeys(program, reachable)) {
			globals.set(key, module.globals.length);
			rootGlobals.push(module.globals.length);
			module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
		}
		if (runtimeNeutral && hasHaxeExceptions) {
			pendingExceptionFlag = module.globals.length;
			module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
			var pendingValue = module.globals.length;
			pendingExceptionValue = pendingValue;
			module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
			rootGlobals.push(pendingValue);
		}
		functions = [];
		var linearState:WasmLinearContextState = {
			functions: functions,
			globals: globals,
			rootGlobals: rootGlobals,
			strings: strings,
			heapStart: heapStart,
			rootBase: rootBase,
			rootTop: rootTop,
			rootFrameTop: rootFrameTop,
			rootLimit: rootLimit,
			markStackTop: markStackTop,
			heapState: heapState,
			reflectionTable: reflectionTable,
			reflectionCount: reflectionCount,
			reflectionBytes: reflectionBytes
		};
		var context = new WasmLinearContext(module, program, layout, options, linearState);
		context.enumStringDescriptors = enumStringDescriptors;
		context.enumStringTable = enumStrings.address;
		context.enumStringRows = enumStrings.count;
		context.classNameTable = classNames.address;
		context.classNameCount = classNames.count;
		context.arrayTypeNameSparseTable = arrayTypeNameSparse.address;
		context.arrayTypeNameSparseCount = arrayTypeNameSparse.count;
		context.gcTraceDenseTable = gcTrace.denseAddress;
		context.gcTraceDenseCount = gcTrace.denseCount;
		context.gcTraceSparseTable = gcTrace.sparseAddress;
		context.gcTraceSparseCount = gcTrace.sparseCount;
		context.pendingExceptionFlag = pendingExceptionFlag;
		context.pendingExceptionValue = pendingExceptionValue;
		linear = context;
	}

	function requiredLinear():WasmLinearContext {
		var context = linear;
		if (context == null)
			throw new InternalError("Linear Wasm context was not initialized");
		return context;
	}

	function requiredRepresentation():WasmRepresentationSet {
		var rep = representation;
		if (rep == null)
			throw new InternalError("Linear Wasm representation was not initialized");
		return rep;
	}

	/** Imports take the first function indices, so they come before every defined function. */
	function addImports():Void {
		WasmModuleSupport.addCNativeImports(module, functions, program, usedCNatives);
		WasmLinearRuntime.addImports(requiredLinear(), usedNatives);
		if (runtimeNeutral)
			fuelImport = WasmRuntimeNeutralProfile.addFuelImport(module);
	}

	/**
	 * Builds the runtime after the program's functions are declared, so a runtime function calls any of them by index:
	 * a failed check calls `std.RuntimeError.raise`, a dynamic string calls each class's `toString`.
	 */
	function buildRuntime():Void {
		var context = requiredLinear();
		var first = module.functions.length;
		if (runtimeNeutral) {
			fuelChargeFunction = WasmRuntimeNeutralProfile.addFuelFunction(module, fuelImport);
			context.fuelChargeFunction = fuelChargeFunction;
		}
		if (stringPool != null) {
			var fn = addLinearStringPoolFunction();
			context.stringPool = stringPool;
			context.stringPoolFn = fn;
			functions.set("__haxeon_string_literal", fn);
		}
		linkRuntime();
		WasmBuiltinRuntime.linkAll(module, functions, program, usedCNatives, options.standardLibrary,
			runtimeNeutral ? requiredFuelFunction() : null);
		WasmLinearGc.build(context);
		allocator = WasmLinearAllocator.build(context);
		functions.set("__haxeon_alloc", allocator);
		// Lane storage comes first: the dynamic-view array runtime is built differently when it is linked.
		WasmLinearValueArrays.register(context, usedNatives);
		WasmLinearRuntime.register(context, usedNatives);
		context.noteRuntime(first, module.functions.length);
	}

	/**
	 * Links the C runtime (native/wasm/heap.c) after every import. It calls back into the collector, whose index is
	 * reserved here and defined by WasmLinearGc.
	 */
	function linkRuntime():Void {
		var context = requiredLinear();
		if (runtimeNeutral && options.wasmLinearRuntime != null)
			throw new InternalError("--wasm-runtime-neutral does not accept a custom wasm32 runtime without fuel instrumentation");
		var runtime = options.wasmLinearRuntime != null
			? options.wasmLinearRuntime : WasmRuntimeLinker.shipped(options.standardLibrary,
			runtimeNeutral ? "linear-runtime-neutral.wasm" : "linear-runtime.wasm");
		context.collectorFunction = module.addFunction(new WasmFunction("__haxeon_gc_collect", {
			parameters: [],
			results: []
		}));
		var exports = WasmRuntimeLinker.link(module, runtime, name -> switch name {
			case "collect": context.collectorFunction;
			case "fuel_charge" if (runtimeNeutral): requiredFuelFunction();
			default: throw new InternalError('The wasm32 runtime imports unknown guest function "$name"');
		}, runtimeNeutral ? requiredFuelFunction() : null);
		function required(name:String):Int {
			var index = exports.get(name);
			if (index == null)
				throw new InternalError('The wasm32 runtime does not export $name');
			return index;
		}
		context.heapAllocFunction = required("haxeon_heap_alloc");
		context.heapSweepFunction = required("haxeon_heap_sweep");
	}

	function declareFunctions():Void {
		methods = [];
		for (object in program.objects)
			for (method in object.methods)
				methods.set(object.name + "." + method.name, method.functionName.name);
		for (fn in program.functions) {
			if (!reachable.exists(fn.symbol.symbolId()))
				continue;
			if (fn.name == "__entry" && preferredEntry != "__entry")
				continue;
			var parameters:Array<WasmValueType> = [];
			for (argument in fn.arguments)
				try
					parameters.push(WasmModuleSupport.requireValueType(argument.type))
				catch (error:haxe.Exception)
					throw new InternalError('Wasm function ${fn.name} has an unsupported parameter type: $error');
			var results:Array<WasmValueType> = [],
				signature = scalarAbi.signatures.get(fn.symbol.symbolId());
			try
				results = signature == null ? WasmModuleSupport.resultTypes(fn.result) : [
					for (result in scalarAbi.resultTypes(signature))
						WasmModuleSupport.requireValueType(result)
				]
			catch (error:haxe.Exception)
				throw new InternalError('Wasm function ${fn.name} has an unsupported result type: $error');
			var type:WasmFunctionType = {parameters: parameters, results: results};
			functions.set(fn.name, module.addFunction(new WasmFunction(fn.name, type)));
		}
	}

	function finishDeclarations():Void {
		var context = requiredLinear();
		closureTypes = WasmModuleSupport.collectClosureTypes(module, program, scalarAbi);
		var linearRepresentation = new WasmLinearRepresentation(layout, allocator, context, scalarAbi, null, null,
			staticClosureDescriptors, closureAdapters);
		representation = new WasmRepresentationSet(linearRepresentation, linearRepresentation, null,
			linearRepresentation, linearRepresentation, loweringContext -> {
				var perFunction = new WasmLinearRepresentation(layout, allocator, context, scalarAbi,
					loweringContext.body, loweringContext.allocateLocal, staticClosureDescriptors, closureAdapters);
				return new WasmRepresentationSet(perFunction, perFunction, null, perFunction, perFunction, null);
			});
		tableSlots = WasmModuleSupport.buildTableSlots(module, functions);
		for (record in staticClosureRecords) {
			var slot = tableSlots.get(record.name);
			if (slot == null)
				throw new InternalError('Static closure target ${record.name} has no table slot');
			record.bytes.setInt32(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET, slot);
		}
		closureAdapters.defineSignatureQuery(module, functions);
		WasmLinearReflection.finalize(context, tableSlots, usedNatives, reachable);
		var exceptionTagType:Null<Int> = !runtimeNeutral
			&& WasmModuleSupport.hasExceptions(program) ? module.typeIndex({
				parameters: [I32],
				results: []
			}) : null; // The module declares one tag; instruction immediates use its tag index, not this type index.
		exceptionTag = exceptionTagType == null ? null : 0;
		module.exceptionTagType = exceptionTagType;
		context.exceptionTag = exceptionTag;
		// Only a patch replaces table entries from outside; a release module keeps its table to itself.
		module.exportTable = module.tableMin != null && options.developmentMetadata != false;
	}

	function lowerFunctions():haxe.io.Bytes {
		var context = requiredLinear();
		var rep = requiredRepresentation();
		var functionsById = new compiler.core.Symbol.SymbolMap<Int>(),
			globalsById = new compiler.core.Symbol.SymbolMap<Int>();
		for (name => index in functions)
			functionsById.set(compiler.core.Symbol.SymbolTable.intern(name), index);
		for (name => index in globals)
			globalsById.set(compiler.core.Symbol.SymbolTable.intern(name), index);
		var metadata = WasmGcRoots.encodeAndVisit(program, (fn, rootPoints) -> {
			if (!reachable.exists(fn.symbol.symbolId())
				|| (fn.name == "__entry" && preferredEntry != "__entry")
				|| fn.name == WasmLinearClosureAdapters.SIGNATURE_FUNCTION)
				return;
			var functionIndex = WasmModuleSupport.requiredFunctionIndex(functions, fn.name);
			var cache = unitCache;
			if (cache != null) {
				var fnType = module.functionType(functionIndex),
					fp = cache.fingerprint(fn, functionIndex, rootPoints),
					reused = cache.tryReuse(fn, functionIndex, fnType, fp);
				if (reused != null) {
					module.setFunction(functionIndex, reused);
					return;
				}
				var beforeFuncs = module.functions.length,
					beforeTypes = module.types.length,
					beforeGlobals = module.globals.length,
					beforeData = module.data.length;
				module.setFunction(functionIndex,
					WasmFunctionLower.lower(module, fn, functionsById, fnType, layout, allocator,
					rootTop, rootFrameTop, rootLimit,
					globalsById, strings, closureTypes, tableSlots, exceptionTag, rootPoints, program,
					rep, staticDataAddresses,
					runtimeNeutral, hasHaxeExceptions, pendingExceptionFlag, pendingExceptionValue));
				deferredCompaction.set(functionIndex, true);
				cache.noteLowered(fn, functionIndex, fp, module, beforeFuncs, beforeTypes, beforeGlobals, beforeData);
			} else {
				module.setFunction(functionIndex,
					WasmFunctionLower.lower(module, fn, functionsById, module.functionType(functionIndex), layout,
					allocator,
					rootTop, rootFrameTop, rootLimit,
					globalsById, strings, closureTypes, tableSlots, exceptionTag, rootPoints, program,
					rep, staticDataAddresses,
					runtimeNeutral, hasHaxeExceptions, pendingExceptionFlag, pendingExceptionValue));
				deferredCompaction.set(functionIndex, true);
			}
		});
		WasmLinearGc.wrapRuntimeFunctions(context, context.runtimePositions);
		WasmTypedInterfaceTables.lower(module, program, functions, tableSlots);
		return metadata;
	}

	function publishMetadata(gcRootMetadata:haxe.io.Bytes):Void {
		if (runtimeNeutral || options.developmentMetadata != false)
			module.customSections.push({name: "haxeon.gc.roots", bytes: gcRootMetadata});
		if (runtimeNeutral)
			module.customSections.push({
				name: WasmRuntimeNeutralProfile.SECTION_NAME,
				bytes: WasmRuntimeNeutralProfile.sectionBytes()
			});
		if (options.developmentMetadata != false) {
			module.customSections.push({name: "haxeon.patch", bytes: WasmPatch.manifest(program, patchChanged)});
			module.customSections.push({name: "haxeon.patch.slots", bytes: WasmPatch.tableManifest(tableSlots)});
		}
		if (contract != null)
			module.customSections.push({
				name: MemoryContractCodec.SECTION_NAME,
				bytes: MemoryContractCodec.encode(contract)
			});
	}

	function requiredFuelFunction():Int {
		if (fuelChargeFunction == null)
			throw new InternalError("Runtime-neutral fuel helper was not initialized");
		return fuelChargeFunction;
	}

	function heapStateWord(offset:Int):Array<compiler.backend.wasm.WasmTypes.WasmInstruction>
		return [I32Const(heapState), I32Load(offset)];

	function finalizeExports():Void {
		var entry = functions.get(preferredEntry);
		if (entry == null)
			throw new InternalError('Wasm entry point $preferredEntry was not emitted');
		var initializer = WasmModuleSupport.hasFunction(program, "__init") ? functions.get("__init") : null;
		if (initializer != null)
			module.start = runtimeNeutral ? addNeutralStart(initializer) : initializer;
		module.exports.push({
			name: "main",
			functionIndex: runtimeNeutral ? addNeutralBoundary("__haxeon_export_main", entry) : entry
		});
		for (exported in exportedFunctions) {
			var exportIndex = functions.get(boundaryExportAdapters.get(exported) ?? exported);
			if (exportIndex == null)
				throw new InternalError('Wasm export "$exported" is not a reachable function');
			module.exports.push({
				name: exported,
				functionIndex: runtimeNeutral ? addNeutralBoundary('__haxeon_export_$exported',
					exportIndex) : exportIndex
			});
		}
		if (runtimeNeutral) {
			var pendingFlag = pendingExceptionFlag;
			pendingExport = module.addFunction(new WasmFunction(WasmRuntimeNeutralProfile.PENDING_EXPORT,
				{parameters: [], results: [I32]}, [], [pendingFlag == null ? I32Const(0) : GlobalGet(pendingFlag)]));
			module.exports.push({name: WasmRuntimeNeutralProfile.PENDING_EXPORT, functionIndex: pendingExport});
		}
		if (options.wasmMemoryStats == true) {
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.heap_base", [I32Const(heapStart)]);
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.heap_top",
				heapStateWord(WasmLayout.HEAP_STATE_HEAP_TOP));
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.root_base", [I32Const(rootBase)]);
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.root_top", [GlobalGet(rootTop)]);
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.root_limit", [I32Const(rootLimit)]);
			// Kept temporarily for hosts that still display the old metadata counters.
			// In-block headers make out-of-line GC metadata a zero-sized region.
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.metadata_base", [I32Const(heapStart)]);
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.metadata_top", [I32Const(heapStart)]);
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.allocation_count",
				heapStateWord(WasmLayout.HEAP_STATE_ALLOCATION_COUNT));
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.allocated_bytes",
				heapStateWord(WasmLayout.HEAP_STATE_ALLOCATION_BYTES));
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.largest_allocation_bytes",
				heapStateWord(WasmLayout.HEAP_STATE_LARGEST_ALLOCATION));
			WasmModuleSupport.addMemoryStatExport(module, "haxeon.memory.collection_count",
				heapStateWord(WasmLayout.HEAP_STATE_COLLECTION_COUNT));
		}
	}

	function addNeutralStart(initializer:Int):Int {
		var type = module.functionType(initializer);
		if (type.parameters.length != 0 || type.results.length != 0)
			throw new InternalError("Runtime-neutral profile requires __init to have type () -> ()");
		var body:Array<compiler.backend.wasm.WasmTypes.WasmInstruction> = [Call(initializer)];
		var pendingFlag = pendingExceptionFlag;
		if (pendingFlag != null)
			body = body.concat([GlobalGet(pendingFlag), If(null), Unreachable, End]);
		body.push(Return);
		return module.addFunction(new WasmFunction("__haxeon_start", {parameters: [], results: []}, [], body));
	}

	function addNeutralBoundary(name:String, target:Int):Int {
		var type = module.functionType(target),
			locals:Array<compiler.backend.wasm.WasmModule.WasmLocal> = [],
			body:Array<compiler.backend.wasm.WasmTypes.WasmInstruction> = [];
		var pendingFlag = pendingExceptionFlag;
		if (pendingFlag != null) {
			var pendingValue = pendingExceptionValue;
			if (pendingValue == null)
				throw new InternalError("Runtime-neutral exception payload was not initialized");
			body.push(I32Const(0));
			body.push(GlobalSet(pendingFlag));
			body.push(I32Const(0));
			body.push(GlobalSet(pendingValue));
		}
		for (index in 0...type.parameters.length)
			body.push(LocalGet(index));
		body.push(Call(target));
		var resultLocals:Array<Int> = [];
		for (result in type.results) {
			var local = type.parameters.length + locals.length;
			locals.push({type: result});
			resultLocals.push(local);
		}
		for (index in 0...resultLocals.length)
			body.push(LocalSet(resultLocals[resultLocals.length - index - 1]));
		if (pendingFlag != null)
			body = body.concat([GlobalGet(pendingFlag), If(null), Unreachable, End]);
		for (local in resultLocals)
			body.push(LocalGet(local));
		body.push(Return);
		return module.addFunction(new WasmFunction(name, type, locals, body));
	}

	/** Lazily materializes pooled UTF-8 string literals into an immortal linear-memory arena below `heapStart`. */
	function addLinearStringPoolFunction():Int {
		var shift = stringPoolNarrow ? 1 : 2,
			loadOffset:compiler.backend.wasm.WasmTypes.WasmInstruction = stringPoolNarrow ? I32Load16U(0) : I32Load(0),
			bytesTypeId = runtimeTypeIds.id(Bytes);
		// Locals: 0=id, 1=cacheSlot, 2=ptr, 3=offset, 4=length (+ 5=cursor, 6=utf16Length, 7=byte when !allAscii)
		var locals:Array<compiler.backend.wasm.WasmModule.WasmLocal> = [
			{type: I32},
			{type: I32},
			{type: I32},
			{type: I32}
		];
		var body:Array<compiler.backend.wasm.WasmTypes.WasmInstruction> = [
			LocalGet(0),
			I32Const(2),
			I32Shl,
			I32Const(stringPoolCacheAddr),
			I32Add,
			LocalTee(1),
			I32Load(0),
			LocalTee(2),
			I32Eqz,
			If(null),
			LocalGet(0),
			I32Const(shift),
			I32Shl,
			I32Const(stringPoolOffsetsAddr),
			I32Add,
			loadOffset,
			LocalSet(3),
			LocalGet(0),
			I32Const(1),
			I32Add,
			I32Const(shift),
			I32Shl,
			I32Const(stringPoolOffsetsAddr),
			I32Add,
			loadOffset,
			LocalGet(3),
			I32Sub,
			LocalSet(4),
			GlobalGet(stringPoolArenaCursor),
			LocalTee(2),
			LocalGet(4),
			I32Const(WasmLayout.STRING_DATA_OFFSET + 8),
			I32Add,
			I32Const(-8),
			I32And,
			I32Add,
			GlobalSet(stringPoolArenaCursor),
			LocalGet(2),
			I32Const(bytesTypeId),
			I32Store(0),
			LocalGet(2),
			LocalGet(4),
			I32Store(WasmLayout.STRING_LENGTH_OFFSET),
			LocalGet(2),
			I32Const(WasmLayout.STRING_DATA_OFFSET),
			I32Add,
			LocalGet(3),
			I32Const(stringPoolBytesAddr),
			I32Add,
			LocalGet(4),
			MemoryCopy
		];
		if (stringPoolAllAscii) {
			for (instruction in [
				LocalGet(2),
				LocalGet(4),
				I32Store(WasmLayout.STRING_UNITS_OFFSET)
			])
				body.push(instruction);
		} else {
			locals.push({type: I32});
			locals.push({type: I32});
			locals.push({type: I32});
			for (instruction in WasmStringPool.utf16LengthLoop(4, 5, 6, 7, [
				LocalGet(3),
				I32Const(stringPoolBytesAddr),
				I32Add,
				LocalGet(5),
				I32Add,
				I32Load8U(0)
			]).concat([
				LocalGet(2),
				LocalGet(6),
				I32Store(WasmLayout.STRING_UNITS_OFFSET)
			]))
				body.push(instruction);
		}
		var tail:Array<WasmInstruction> = [LocalGet(1), LocalGet(2), I32Store(0), End, LocalGet(2), Return];
		for (instruction in tail)
			body.push(instruction);
		return module.addFunction(new WasmFunction("__haxeon_string_literal", {parameters: [I32], results: [I32]},
			locals, body));
	}
}

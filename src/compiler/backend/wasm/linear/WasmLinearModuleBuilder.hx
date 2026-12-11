package compiler.backend.wasm.linear;

import compiler.ir.model.IrTypeTools;
import compiler.core.InternalError;
import compiler.ir.analysis.IrReachability;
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
import compiler.backend.wasm.incremental.WasmPatch;
import compiler.backend.wasm.lower.WasmFuelMetering;
import compiler.backend.wasm.runtime.WasmRuntimeLinker;
import compiler.backend.wasm.runtime.WasmRuntimeNeutralProfile;
import compiler.backend.wasm.linear.WasmLinearRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmRepresentationSet;
import compiler.backend.wasm.WasmTarget.WasmTargetConfig;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.linear.WasmLinearAllocator;
import compiler.backend.wasm.linear.WasmLinearContext;
import compiler.backend.wasm.linear.WasmLinearContext.WasmLinearContextState;
import compiler.backend.wasm.linear.WasmLinearGc;
import compiler.backend.wasm.linear.WasmLinearRuntime;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrEnum;
import compiler.ir.verify.IrVerifier;
import compiler.backend.wasm.lower.WasmFlattenValueFields;
import compiler.backend.wasm.WasmValueLayout;
import compiler.backend.wasm.incremental.WasmUnitCache;
import compiler.backend.wasm.lower.WasmExceptionLowering;
import compiler.backend.wasm.lower.WasmOptimizer;
import compiler.backend.wasm.lower.WasmScalarClosureEscapes;
import compiler.backend.wasm.runtime.WasmCryptoRuntime;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
import compiler.backend.wasm.runtime.WasmReflectionTable;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.backend.wasm.runtime.WasmTypedInterfaceTables;
import compiler.backend.wasm.runtime.WasmValueLaneRuntime;

/** Owns construction and lowering of a complete Linear32 Wasm module. */
class WasmLinearModuleBuilder {
	final program:IrProgram;
	final logicalProgram:IrProgram;
	final enumDeclarations:Array<IrEnum>;
	final options:BackendOptions;
	final patchChanged:Null<Array<String>>;
	final target:WasmTargetConfig;
	final module:WasmModule;

	var importMemory:Bool;
	var contract:Null<MemoryContract>;
	var exportedFunctions:Array<String>;
	var boundaryExportNames:Array<String>;
	var boundaryExportAdapters:Map<String, String>;
	var preferredEntry:String;
	var reachable:Map<String, Bool>;
	var stringifiableEnums:Map<String, Bool>;
	var usedCNatives:Map<String, Bool>;
	var usedNatives:Map<String, Bool>;
	var layout:WasmLayout;
	var strings:Map<String, Int>;
	var rootBase:Int;
	var rootTop:Int;
	var rootFrameTop:Int;
	var rootLimit:Int;
	var heapStart:Int;
	var heapState:Int;
	var reflectionTable:Int;
	var reflectionCount:Int;
	var reflectionBytes:Null<haxe.io.Bytes>;
	var markStackTop:Int;
	var rootGlobals:Array<Int>;
	var functions:Map<String, Int>;
	var globals:Map<String, Int>;
	var linear:WasmLinearContext;
	var allocator:Int;
	var methods:Map<String, String>;
	var fuelImport = -1;
	var staticDataAddresses:Map<String, Int>;
	var staticClosureDescriptors:Map<String, Int>;
	var staticClosureRecords:Map<String, {name:String, bytes:haxe.io.Bytes}>;
	var closureTypes:Map<String, WasmClosureTypes>;
	var representation:WasmRepresentationSet;
	var tableSlots:Map<String, Int>;
	var exceptionTag:Null<Int>;
	var runtimeNeutral:Bool;
	var hasHaxeExceptions:Bool;
	var pendingExceptionFlag:Null<Int>;
	var pendingExceptionValue:Null<Int>;
	var fuelChargeFunction:Null<Int>;
	/** The runtime-neutral export a host reads after a trap; fuel does not meter it. */
	var pendingExport = -1;
	var closureAdapters:WasmLinearClosureAdapters;
	var scalarAbi:WasmScalarAbi;
	var fieldLowering:WasmFlattenValueFields;
	var unitStore:Null<compiler.query.StoredBackendUnits>;
	var unitCache:Null<WasmUnitCache>;
	final deferredCompaction:Map<Int, Bool> = [];

	public function new(program:IrProgram, logicalProgram:IrProgram, enumDeclarations:Array<IrEnum>,
			options:BackendOptions, patchChanged:Null<Array<String>>,
			target:WasmTargetConfig) {
		this.program = program;
		this.logicalProgram = logicalProgram;
		this.enumDeclarations = enumDeclarations;
		this.options = options;
		this.patchChanged = patchChanged;
		this.target = target;
		module = new WasmModule(target.debugNames ? "haxeon" : null);
		module.runtimeTypeIds = compiler.backend.wasm.WasmTypeIdPlan.forProgram(program);
	}

	public static function compile(program:IrProgram, options:BackendOptions, patchChanged:Null<Array<String>>,
			target:WasmTargetConfig,
			?unitStore:compiler.query.StoredBackendUnits):compiler.backend.wasm.WasmCompilation {
		var logical = new IrProgram(program.entryPoint);
		logical.functions = program.functions.copy();
		logical.objects = program.objects.copy();
		logical.natives = program.natives.copy();
		logical.cNatives = program.cNatives;
		logical.interfaces = program.interfaces;
		logical.enums = program.enums;
		logical.staticFields = program.staticFields;
		logical.keepFacts(program);
		var boundaryExports = WasmModuleSupport.exportedFunctions(logical,
			options.exports == null ? [] : options.exports),
			boundaryPlan = new WasmScalarAbi(logical, boundaryExports, true),
			exportAdapters:Map<String, String> = [];
		logical = WasmScalarClosureEscapes.rewrite(logical, boundaryPlan.scalarClosures,
			boundaryExports, exportAdapters);
		// Keep the inline-value Dynamic-boundary invariant while verifying the
		// explicit closure adapters generated for this target.
		IrVerifier.verify(logical);
		var roots = [
			for (name in boundaryExports)
				exportAdapters.exists(name) ? exportAdapters.get(name) : name
		];
		if (WasmModuleSupport.hasFunction(logical, "__init"))
			roots.push("__init");
		var entry = WasmModuleSupport.hasFunction(logical,
			"main") ? "main" : WasmModuleSupport.hasFunction(logical, "Main.main") ? "Main.main" : logical.entryPoint;
		var originalCount = logical.functions.length,
			adapters = WasmLinearClosureAdapters.generate(logical, boundaryPlan.scalarClosures, entry, roots),
			existing = logical.functions.slice(0, originalCount),
			generated = logical.functions.slice(originalCount);
		generated = compiler.ir.passes.values.IrValueInterfaceBoxes.rewrite(generated, logical.objects,
			logical.interfaces, logical.createdClasses, existing);
		generated = compiler.ir.passes.objects.IrCheckedDynamicCasts.rewrite(generated, logical.objects,
			logical.natives, true, existing);
		logical.functions = existing.concat(generated);
		while (true) {
			var missing = WasmDynamicCalls.missingVarargsAdapters(logical.functions, logical.enums);
			if (missing.length == 0)
				break;
			logical.functions = logical.functions.concat(missing);
		}
		// Interface/cast adapters may have been generated after the initial
		// signature rewrite. Keep their checked closure casts on the target ABI too.
		adapters.rewriteSignatureChecks();
		compiler.ir.passes.enums.IrEnumTagLowering.escapes(logical);
		if (!Lambda.exists(logical.natives, n -> n.name == "__std_is_of_type") && generated.length > 0)
			logical.natives.push({
				name: "__std_is_of_type",
				library: "haxeon_runtime",
				symbol: "__std_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		IrVerifier.verify(logical);
		// The flatten is checked on its own, before the scalar ABI: what the ABI makes (its result fields) is not IR the verifier
		// reads, and `abi.validate` checks it instead. That flatten, the ABI and the module's layout each read `logical`, and
		// none may edit what another reads.
		logical.freezeBodies();
		var values = new WasmValueLayout(logical),
			verified = new WasmFlattenValueFields(logical).rewrite();
		verified.objects = [for (object in logical.objects)
			{
				name: object.name,
				isValue: object.isValue,
				nativeLayout: object.nativeLayout,
				base: object.base,
				interfaces: object.interfaces,
				fields: values.fields(object.fields),
				methods: object.methods
			}];
		IrVerifier.verify(verified);
		var exports = [
			for (name in boundaryExports)
				exportAdapters.exists(name) ? exportAdapters.get(name) : name
		],
			abi = new WasmScalarAbi(logical, exports, false,
				true),
			scalar = abi.rewrite(),
			fields = new WasmFlattenValueFields(scalar, name -> {
				var signature = abi.signatures.get(name);
				return signature != null && signature.throwsReceiver;
			}), flattened = fields.rewrite();
		flattened.objects = [for (object in logical.objects)
			{
				name: object.name,
				isValue: object.isValue,
				nativeLayout: object.nativeLayout,
				base: object.base,
				interfaces: object.interfaces,
				fields: values.fields(object.fields),
				methods: object.methods
			}];
		var physicalObjects =
			compiler.ir.model.IrObjectTable.of([for (object in flattened.objects) object.name => object]);
		var scalarScratch = new compiler.ir.model.IrPassScratch();
		flattened.functions = [for (fn in flattened.functions) {
			var signature = abi.signatures.get(fn.name);
			signature != null
				&& signature.throwsReceiver ? fn : compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(fn,
				physicalObjects, scalarScratch, true);
		}];
		abi.validate(flattened);
		var enumDeclarations = logical.enums;
		if (options.developmentMetadata == false) {
			flattened = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(flattened);
			logical = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(logical);
		}
		var builder = new WasmLinearModuleBuilder(flattened, logical, enumDeclarations, options, patchChanged, target);
		builder.boundaryExportNames = boundaryExports;
		builder.boundaryExportAdapters = exportAdapters;
		builder.closureAdapters = adapters;
		builder.scalarAbi = abi;
		builder.fieldLowering = fields;
		builder.unitStore = unitStore;
		return builder.compileModule();
	}

	function compileModule():compiler.backend.wasm.WasmCompilation {
		prepareModule();
		addImports();
		declareFunctions();
		buildRuntime();
		finishDeclarations();
		if (unitStore != null) {
			unitCache = new WasmUnitCache(unitStore,
				WasmUnitCache.LINEAR_FORMAT, options, program, module, functions, globals,
				strings, methods, tableSlots, staticDataAddresses, closureTypes, [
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
		WasmOpportunityCensus.report(module, "wasm32");
		return {
			artifact: {target: options.target, bytes: WasmEncoder.encode(module)},
			runtimeTypeIds: module.runtimeTypeIds,
			reusedFunctions: unitCache == null ? 0 : unitCache.reusedFunctions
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
		preferredEntry = WasmModuleSupport.hasFunction(program,
			"main") ? "main" : WasmModuleSupport.hasFunction(program, "Main.main") ? "Main.main" : program.entryPoint;
		var roots = [
			for (name in exportedFunctions)
				boundaryExportAdapters.exists(name) ? boundaryExportAdapters.get(name) : name
		];
		if (WasmModuleSupport.hasFunction(program, "__init"))
			roots.push("__init");
		reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots);
		var plannedFunctions:Map<String, Bool> = [],
			rootSet:Map<String, Bool> = [];
		for (fn in program.functions)
			plannedFunctions.set(fn.name, true);
		var changed = true;
		while (changed) {
			changed = scalarAbi.retainOriginals(reachable, roots);
			if (fieldLowering.retainOriginals(reachable, roots))
				changed = true;
			if (scalarAbi.retainVirtualTargets(program, reachable, roots))
				changed = true;
			for (root in roots)
				rootSet.set(root, true);
			for (fn in program.functions)
				if (reachable.exists(fn.name)) {
					var body = fn.encodedBody();
					for (row in body.rows())
						if (body.opcode(row) == IrOpcode.SafeCast) {
							var type = body.valueType(body.output(row));
							if (type.match(Function(_, _))) {
								var name = closureAdapters.castName(type);
								if (plannedFunctions.exists(name) && !rootSet.exists(name)) {
									roots.push(name);
									rootSet.set(name, true);
									changed = true;
								}
							}
						}
				}
			if (changed)
				reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots);
		}
		usedCNatives = WasmModuleSupport.reachableCNatives(program, reachable);
		usedNatives = IrReachability.natives(program, reachable);
		WasmValueLaneRuntime.attach(program, reachable, usedNatives);
		stringifiableEnums = usedNatives.exists("__std_string") ? WasmModuleSupport.stringifiableEnums(program,
			reachable) : [];
		var enumStringDescriptors = new EnumStringDescriptors(program, stringifiableEnums, enumDeclarations);
		layout = new WasmLayout(program, logicalProgram, module.runtimeTypeIds);
		strings = [];
		var nextData = memoryBase + WasmLayout.STRING_DATA_OFFSET;
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.ConstString) {
					var value = body.string(row);
					if (!strings.exists(value)) {
						var bytes = WasmModuleSupport.stringBytes(value, module.runtimeTypeIds);
						var offset = nextData;
						module.data.push({offset: offset, bytes: bytes, censusCategory: "strings"});
						strings.set(value, offset);
						nextData = WasmModuleSupport.align(offset + bytes.length, 8);
					}
				}
		}
		for (value in ["null", "true", "false",
			"Object"].concat(WasmLinearRuntime.dynamicStringConstants(program, enumStringDescriptors))
			.concat(WasmLinearDynamicArrays.runtimeStrings(program)))
			if (!strings.exists(value)) {
				var bytes = WasmModuleSupport.stringBytes(value, module.runtimeTypeIds),
					offset = nextData;
				module.data.push({offset: offset, bytes: bytes, censusCategory: "strings"});
				strings.set(value, offset);
				nextData = WasmModuleSupport.align(offset + bytes.length, 8);
			}
		var enumStrings = WasmLinearEnumStringTable.place(module, enumStringDescriptors, layout, strings, nextData);
		nextData = enumStrings.end;
		var staticData = WasmModuleSupport.placeStaticData(program, module, nextData, reachable);
		nextData = staticData.end;
		staticDataAddresses = staticData.addresses;
		staticClosureDescriptors = [];
		staticClosureRecords = [];
		for (fn in program.functions)
			if (reachable.exists(fn.name)) {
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
		var reflectionSize = WasmReflectionTable.tableSize(program, module.runtimeTypeIds);
		if (reflectionSize > 0) {
			reflectionTable = WasmModuleSupport.align(nextData, 8);
			reflectionCount = Std.int(reflectionSize / WasmReflectionTable.ROW_SIZE);
			reflectionBytes = haxe.io.Bytes.alloc(reflectionSize);
			module.data.push({offset: reflectionTable, bytes: reflectionBytes, censusCategory: "reflection"});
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
			pendingExceptionValue = module.globals.length;
			module.globals.push({type: I32, mutable: true, init: [I32Const(0)]});
			rootGlobals.push(pendingExceptionValue);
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
		linear = new WasmLinearContext(module, program, layout, options, linearState);
		linear.enumStringDescriptors = enumStringDescriptors;
		linear.enumStringTable = enumStrings.address;
		linear.enumStringRows = enumStrings.count;
		linear.pendingExceptionFlag = pendingExceptionFlag;
		linear.pendingExceptionValue = pendingExceptionValue;
	}

	/** Imports take the first function indices, so they come before every defined function. */
	function addImports():Void {
		WasmModuleSupport.addCNativeImports(module, functions, program, usedCNatives);
		WasmLinearRuntime.addImports(linear, usedNatives);
		if (runtimeNeutral)
			fuelImport = WasmRuntimeNeutralProfile.addFuelImport(module);
	}

	/**
	 * Builds the runtime after the program's functions are declared, so a runtime function calls any of them by index:
	 * a failed check calls `std.RuntimeError.raise`, a dynamic string calls each class's `toString`.
	 */
	function buildRuntime():Void {
		var first = module.functions.length;
		if (runtimeNeutral) {
			fuelChargeFunction = WasmRuntimeNeutralProfile.addFuelFunction(module, fuelImport);
			linear.fuelChargeFunction = fuelChargeFunction;
		}
		linkRuntime();
		WasmCryptoRuntime.link(module, functions, program, usedCNatives, options.standardLibrary,
			runtimeNeutral ? requiredFuelFunction() : null);
		WasmLinearGc.build(linear);
		allocator = WasmLinearAllocator.build(linear);
		functions.set("__haxeon_alloc", allocator);
		// Lane storage comes first: the dynamic-view array runtime is built differently when it is linked.
		WasmLinearValueArrays.register(linear, usedNatives);
		WasmLinearRuntime.register(linear, usedNatives);
		linear.noteRuntime(first, module.functions.length);
	}

	/**
	 * Links the C runtime (native/wasm/heap.c) after every import. It calls back into the collector, whose index is
	 * reserved here and defined by WasmLinearGc.
	 */
	function linkRuntime():Void {
		if (runtimeNeutral && options.wasmLinearRuntime != null)
			throw new InternalError("--wasm-runtime-neutral does not accept a custom wasm32 runtime without fuel instrumentation");
		var runtime = options.wasmLinearRuntime != null
			? options.wasmLinearRuntime : WasmRuntimeLinker.shipped(options.standardLibrary,
			runtimeNeutral ? "linear-runtime-neutral.wasm" : "linear-runtime.wasm");
		linear.collectorFunction = module.addFunction(new WasmFunction("__haxeon_gc_collect", {
			parameters: [],
			results: []
		}));
		var exports = WasmRuntimeLinker.link(module, runtime, name -> switch name {
			case "collect": linear.collectorFunction;
			case "fuel_charge" if (runtimeNeutral): requiredFuelFunction();
			default: throw new InternalError('The wasm32 runtime imports unknown guest function "$name"');
		}, runtimeNeutral ? requiredFuelFunction() : null);
		function required(name:String):Int {
			var index = exports.get(name);
			if (index == null)
				throw new InternalError('The wasm32 runtime does not export $name');
			return index;
		}
		linear.heapAllocFunction = required("haxeon_heap_alloc");
		linear.heapSweepFunction = required("haxeon_heap_sweep");
	}

	function declareFunctions():Void {
		methods = [];
		for (object in program.objects)
			for (method in object.methods)
				methods.set(object.name + "." + method.name, method.functionName.name);
		for (fn in program.functions) {
			if (!reachable.exists(fn.name))
				continue;
			if (fn.name == "__entry" && preferredEntry != "__entry")
				continue;
			var parameters:Array<WasmValueType> = [];
			for (argument in fn.arguments)
				try
					parameters.push(WasmModuleSupport.requireValueType(argument.type))
				catch (error:Dynamic)
					throw new InternalError('Wasm function ${fn.name} has an unsupported parameter type: $error');
			var results:Array<WasmValueType> = [],
				signature = scalarAbi.signatures.get(fn.name);
			try
				results = signature == null ? WasmModuleSupport.resultTypes(fn.result) : [
					for (result in scalarAbi.resultTypes(signature))
						WasmModuleSupport.requireValueType(result)
				]
			catch (error:Dynamic)
				throw new InternalError('Wasm function ${fn.name} has an unsupported result type: $error');
			var type:WasmFunctionType = {parameters: parameters, results: results};
			functions.set(fn.name, module.addFunction(new WasmFunction(fn.name, type)));
		}
	}

	function finishDeclarations():Void {
		closureTypes = WasmModuleSupport.collectClosureTypes(module, program, scalarAbi);
		var linearRepresentation = new WasmLinearRepresentation(layout, allocator, linear, scalarAbi, null, null,
			staticClosureDescriptors, closureAdapters);
		representation = new WasmRepresentationSet(linearRepresentation, linearRepresentation, null,
			linearRepresentation, linearRepresentation, context -> {
				var perFunction = new WasmLinearRepresentation(layout, allocator, linear, scalarAbi,
					context.body, context.allocateLocal, staticClosureDescriptors, closureAdapters);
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
		WasmLinearReflection.finalize(linear, tableSlots);
		var exceptionTagType:Null<Int> = !runtimeNeutral
			&& WasmModuleSupport.hasExceptions(program) ? module.typeIndex({
				parameters: [I32],
				results: []
			}) : null; // The module declares one tag; instruction immediates use its tag index, not this type index.
		exceptionTag = exceptionTagType == null ? null : 0;
		module.exceptionTagType = exceptionTagType;
		linear.exceptionTag = exceptionTag;
		// Only a patch replaces table entries from outside; a release module keeps its table to itself.
		module.exportTable = module.tableMin != null && options.developmentMetadata != false;
	}

	function lowerFunctions():haxe.io.Bytes {
		var metadata = WasmGcRoots.encodeAndVisit(program, (fn, rootPoints) -> {
			if (!reachable.exists(fn.name)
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
					WasmFunctionLower.lower(module, fn, functions, fnType, layout, allocator,
					rootTop, rootFrameTop, rootLimit,
					globals, strings, methods, closureTypes, tableSlots, exceptionTag, rootPoints, program,
					representation, staticDataAddresses,
					runtimeNeutral, hasHaxeExceptions, pendingExceptionFlag, pendingExceptionValue, true));
				deferredCompaction.set(functionIndex, true);
				cache.noteLowered(fn, functionIndex, fp, module, beforeFuncs, beforeTypes, beforeGlobals, beforeData);
			} else {
				module.setFunction(functionIndex,
					WasmFunctionLower.lower(module, fn, functions, module.functionType(functionIndex), layout,
					allocator,
					rootTop, rootFrameTop, rootLimit,
					globals, strings, methods, closureTypes, tableSlots, exceptionTag, rootPoints, program,
					representation, staticDataAddresses,
					runtimeNeutral, hasHaxeExceptions, pendingExceptionFlag, pendingExceptionValue, true));
				deferredCompaction.set(functionIndex, true);
			}
		});
		WasmLinearGc.wrapRuntimeFunctions(linear, linear.runtimePositions);
		WasmTypedInterfaceTables.lower(module, functions, tableSlots);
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
			var exportIndex = functions.get(boundaryExportAdapters.exists(exported)
				? boundaryExportAdapters.get(exported) : exported);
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
}

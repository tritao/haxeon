package compiler.backend.wasm;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.MemoryContract.MemoryContract;
import compiler.backend.MemoryContract.MemoryContractCodec;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.gc.WasmGcRoots.WasmSafepoint;
import compiler.backend.wasm.incremental.WasmPatch;
import compiler.backend.wasm.incremental.WasmUnitCache;
import compiler.backend.wasm.lower.WasmExceptionLowering;
import compiler.backend.wasm.lower.WasmFailureOutlining;
import compiler.backend.wasm.lower.WasmOptimizer;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.passes.objects.IrTypedDispatch;

typedef WasmMemoryConfig = {
	final importMemory:Bool;
	final contract:Null<MemoryContract>;
	final memoryBase:Int;
}

/**
 * Shared module-builder scaffolding between `WasmLinearModuleBuilder` and `WasmGcModuleBuilder`: memory-contract
 * validation, symbol tables, unit-cache-backed function lowering, common metadata/export registration, and the
 * post-lowering optimize / exception-lower / instrument / ICF / census / coalesce / encode pipeline.
 */
class WasmModulePipeline {
	public static function validateMemoryConfig(options:BackendOptions):WasmMemoryConfig {
		var importMemory = options.importMemory == true,
			contract = options.memoryContract,
			memoryBase = contract == null ? (options.memoryBase == null ? 0 : options.memoryBase) : contract.guestBase;
		if (contract != null) {
			if (!importMemory)
				throw new InternalError("A Wasm memory contract requires imported memory");
			MemoryContractCodec.validate(contract);
		}
		if (memoryBase < 0 || (memoryBase & 7) != 0)
			throw new InternalError('Wasm memory base must be a non-negative 8-byte-aligned value, got $memoryBase');
		return {
			importMemory: importMemory,
			contract: contract,
			memoryBase: memoryBase
		};
	}

	public static function configureModuleMemory(module:WasmModule, options:BackendOptions,
			config:WasmMemoryConfig):Void {
		module.importMemory = config.importMemory;
		module.sharedMemory = options.sharedMemory == true;
		if (module.sharedMemory) {
			var contract = config.contract;
			if (!config.importMemory || contract == null || contract.memorySize <= 0)
				throw new InternalError("Shared Wasm memory requires imported memory and a bounded contract");
			module.memoryMax = WasmModuleSupport.memoryPages(contract.memorySize);
		}
	}

	public static function populateMethods(program:IrProgram, methods:Map<String, String>):Void {
		for (object in program.objects)
			for (method in object.methods)
				methods.set(object.name + "." + method.name, method.functionName.name);
	}

	public static function symbolIndexMap(entries:Map<String, Int>):SymbolMap<Int> {
		var byId = new SymbolMap<Int>();
		for (name => index in entries)
			byId.set(SymbolTable.intern(name), index);
		return byId;
	}

	/**
	 * Lowers one IR function into `module` at `functionIndex`, reusing a cached encoded body when `unitCache` hits and
	 * recording newly lowered functions eligible for caching.
	 *
	 * A typed dispatcher is always lowered: `WasmTypedInterfaceTables` then moves its instructions to a fallback function and
	 * puts a table lookup in its place. A cached body has no instructions to move, and what the cache would save is the lookup,
	 * which calls functions that only this module has at those indices.
	 */
	public static function lowerFunctionWithCache(module:WasmModule, unitCache:Null<WasmUnitCache>,
			deferredCompaction:Map<Int, Bool>, fn:IrFunction, functionIndex:Int,
			rootPoints:Array<WasmSafepoint>, lower:(WasmFunctionType) -> WasmFunction,
			?canCache:() -> Bool):Void {
		if (unitCache != null && !IrTypedDispatch.isDispatcher(fn.kind)) {
			var fnType = module.functionType(functionIndex),
				fp = unitCache.fingerprint(fn, functionIndex, rootPoints),
				reused = unitCache.tryReuse(fn, functionIndex, fnType, fp);
			if (reused != null) {
				module.setFunction(functionIndex, reused);
				return;
			}
			var beforeFuncs = module.functions.length,
				beforeTypes = module.types.length,
				beforeGlobals = module.globals.length,
				beforeData = module.data.length;
			module.setFunction(functionIndex, lower(fnType));
			deferredCompaction.set(functionIndex, true);
			if (canCache == null || canCache())
				unitCache.noteLowered(fn, functionIndex, fp, module, beforeFuncs, beforeTypes, beforeGlobals,
					beforeData);
		} else {
			module.setFunction(functionIndex, lower(module.functionType(functionIndex)));
			deferredCompaction.set(functionIndex, true);
		}
	}

	/** Appends the development patch manifests and optional memory-contract custom section shared by both backends. */
	public static function publishCommonMetadata(module:WasmModule, options:BackendOptions, patchProgram:IrProgram,
			patchChanged:Null<Array<String>>, tableSlots:Map<String, Int>, contract:Null<MemoryContract>):Void {
		if (options.developmentMetadata != false) {
			module.customSections.push({name: "haxeon.patch", bytes: WasmPatch.manifest(patchProgram, patchChanged)});
			module.customSections.push({name: "haxeon.patch.slots", bytes: WasmPatch.tableManifest(tableSlots)});
		}
		if (contract != null)
			module.customSections.push({
				name: MemoryContractCodec.SECTION_NAME,
				bytes: MemoryContractCodec.encode(contract)
			});
	}

	/** Registers the `"main"` export and every host-visible export in `exportedFunctions`. */
	public static function addStandardExports(module:WasmModule, functions:Map<String, Int>, preferredEntry:String,
			exportedFunctions:Array<String>, exportAdapters:Map<String, String>, targetLabel:String,
			?wrapExport:(name:String, index:Int) -> Int):Void {
		var entry = functions.get(preferredEntry);
		if (entry == null)
			throw new InternalError('Wasm$targetLabel entry point $preferredEntry was not emitted');
		var entryIndex:Int = entry;
		module.exports.push({
			name: "main",
			functionIndex: wrapExport == null ? entryIndex : wrapExport("__haxeon_export_main", entryIndex)
		});
		for (exported in exportedFunctions) {
			var exportName = exportAdapters.get(exported) ?? exported,
				exportIndex = functions.get(exportName);
			if (exportIndex == null)
				throw new InternalError('Wasm$targetLabel export "$exported" is not a reachable function');
			var index:Int = exportIndex;
			module.exports.push({
				name: exported,
				functionIndex: wrapExport == null ? index : wrapExport('__haxeon_export_$exported', index)
			});
		}
	}

	/** Runs the shared post-lowering optimization, exception-lowering, instrumentation, ICF, census, coalesce, and encode steps. */
	public static function finalizeAndEncode(module:WasmModule, options:BackendOptions,
			deferredCompaction:Map<Int, Bool>, unitCache:Null<WasmUnitCache>, runtimeTypeIds:WasmTypeIdPlan,
			censusTarget:String, ?instrument:(WasmModule) -> Void):WasmCompilation {
		WasmOptimizer.compactAndOptimizeModule(module, deferredCompaction);
		// The legacy form stays available for engines without try_table, such as WAMR's interpreter.
		if (options.wasmLegacyExceptions != true)
			WasmExceptionLowering.lower(module);
		if (instrument != null)
			instrument(module);
		if (unitCache != null)
			unitCache.finalize(module);
		// One buffer for every encoding of the module's functions: to compare them, then for the module itself.
		var scratch = new std.bytes.BytesBuffer();
		WasmFailureOutlining.run(module);
		WasmOptimizer.foldIdenticalFunctions(module, scratch);
		// Development tools and patches compare a module with the one before it, so it keeps its order.
		var plan = options.developmentMetadata == false ? new WasmIndexPlan(module) : null;
		WasmOpportunityCensus.report(module, censusTarget, options.irCensus == true, plan);
		WasmOptimizer.coalesceDataSegments(module);
		return {
			artifact: {target: options.target, bytes: WasmEncoder.encode(module, scratch, plan)},
			runtimeTypeIds: runtimeTypeIds,
			reusedFunctions: unitCache == null ? 0 : unitCache.reusedFunctions
		};
	}
}

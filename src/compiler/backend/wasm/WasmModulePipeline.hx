package compiler.backend.wasm;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.MemoryContract.MemoryContract;
import compiler.backend.MemoryContract.MemoryContractCodec;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.incremental.WasmPatch;
import compiler.backend.wasm.incremental.WasmUnitCache;
import compiler.backend.wasm.linear.WasmGcRoots.WasmSafepoint;
import compiler.backend.wasm.lower.WasmExceptionLowering;
import compiler.backend.wasm.lower.WasmFailureOutlining;
import compiler.backend.wasm.lower.WasmOptimizer;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.IrVerifier;
import compiler.ir.passes.objects.IrErasedSlotRefinement;
import compiler.ir.passes.objects.IrTypedDispatch;

typedef WasmMemoryConfig = {
	final importMemory:Bool;
	final contract:Null<MemoryContract>;
	final memoryBase:Int;
}

/**
 * The passes of one backend's own over its module, named by where in `WasmModulePipeline.finalizeAndEncode` each runs. An
 * interface rather than the passes themselves, so that the pipeline both backends share reaches neither backend's.
 */
interface WasmModuleStages {
	/** Rewrites the compacted bodies, before their exceptions are lowered. */
	function afterCompaction(module:WasmModule):Void;

	/** Finishes the lowered bodies, before the unit cache stores them and the outlining and folding compare them. */
	function afterExceptionLowering(module:WasmModule):Void;
}

/**
 * Shared module-builder scaffolding between `WasmLinearModuleBuilder` and `WasmGcModuleBuilder`: memory-contract
 * validation, symbol tables, unit-cache-backed function lowering, common metadata/export registration, and the
 * post-lowering optimize / exception-lower / instrument / ICF / census / coalesce / encode pipeline.
 */
class WasmModulePipeline {
	/**
	 * Whether a Wasm build narrows its erased slots (`IrErasedSlotRefinement`): a release build alone, as a development module
	 * takes patches whose code may write what this program does not, into layouts they must agree on.
	 */
	public static function narrowsErasedSlots(options:BackendOptions, patching:Bool):Bool
		return options.developmentMetadata == false && !patching;

	/**
	 * `program` with its erased slots narrowed where `narrowsErasedSlots`, for both reference models. It takes the program
	 * after Dynamic erasure and the dynamic call adapters, whose writes, like those of the reflection helpers, are then
	 * instructions it reads. HashLink's runtime writes fields and calls methods by name itself, so this is Wasm's alone.
	 */
	public static function narrowErasedSlots(program:IrProgram, options:BackendOptions, patching:Bool):IrProgram {
		if (!narrowsErasedSlots(options, patching))
			return program;
		var narrowed = IrErasedSlotRefinement.run(program,
			WasmModuleSupport.exportedFunctions(program, options.exports == null ? [] : options.exports));
		if (WasmModuleSupport.checksTargetIr(options))
			IrVerifier.verify(narrowed);
		return narrowed;
	}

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
			rootPoints:Array<WasmSafepoint>, lower:(WasmFunctionType) -> WasmFunction):Void {
		if (unitCache != null && !IrTypedDispatch.isDispatcher(fn.kind)) {
			var fnType = module.functionType(functionIndex),
				fp = unitCache.fingerprint(fn, functionIndex, rootPoints),
				mark = unitCache.beginLowering(),
				reused = unitCache.tryReuse(fn, functionIndex, fnType, fp, mark);
			if (reused != null) {
				module.setFunction(functionIndex, reused);
				return;
			}
			module.setFunction(functionIndex, lower(fnType));
			deferredCompaction.set(functionIndex, true);
			unitCache.noteLowered(fn, functionIndex, fp, mark);
		} else {
			module.setFunction(functionIndex, lower(module.functionType(functionIndex)));
			deferredCompaction.set(functionIndex, true);
		}
	}

	/** Appends the development patch manifests and optional memory-contract custom section shared by both backends. */
	public static function publishCommonMetadata(module:WasmModule, options:BackendOptions, patchProgram:IrProgram,
			patchChanged:Null<Array<String>>, tableSlots:Map<String, Int>, contract:Null<MemoryContract>,
			?targetCache:WasmTargetCache):Void {
		if (options.developmentMetadata != false) {
			var patchBytes = patchChanged == null && targetCache != null
				? targetCache.patchManifest(patchProgram, options.checkReuse == true)
				: WasmPatch.manifest(patchProgram, patchChanged);
			module.customSections.push({name: "haxeon.patch", bytes: patchBytes});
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

	/**
	 * Runs the passes over a lowered module, in this order, and encodes it: compaction, `stages.afterCompaction`, exception
	 * lowering, `stages.afterExceptionLowering`, the unit cache, constant calls, failure outlining, function folding, the
	 * census and data coalescing.
	 */
	public static function finalizeAndEncode(module:WasmModule, options:BackendOptions,
			deferredCompaction:Map<Int, Bool>, unitCache:Null<WasmUnitCache>, runtimeTypeIds:WasmTypeIdPlan,
			censusTarget:String, stages:WasmModuleStages):WasmCompilation {
		WasmOptimizer.compactAndOptimizeModule(module, deferredCompaction);
		stages.afterCompaction(module);
		// The legacy form stays available for engines without try_table, such as WAMR's interpreter.
		if (options.wasmLegacyExceptions != true)
			WasmExceptionLowering.lower(module);
		stages.afterExceptionLowering(module);
		var release = options.developmentMetadata == false;
		// Whole-module size optimizations (constant-call propagation, failure outlining, ICF, index reordering) run in
		// release builds only. Development builds keep functions at their declared indices with distinct names and can
		// keep reused cached bodies pre-encoded straight through validation and module encoding unless data-segment
		// coalescing moves a passive segment.
		if (unitCache != null)
			unitCache.finalize(module, release || WasmOptimizer.wouldMovePassiveData(module));
		var scratch = new std.bytes.BytesBuffer();
		if (release) {
			WasmOptimizer.propagateConstantCalls(module);
			WasmFailureOutlining.run(module);
			WasmOptimizer.foldIdenticalFunctions(module, scratch);
		}
		// Development tools and patches compare a module with the one before it, so it keeps its order.
		var plan = release ? new WasmIndexPlan(module) : null;
		WasmOpportunityCensus.report(module, censusTarget, options.irCensus == true, plan);
		WasmOptimizer.coalesceDataSegments(module);
		return {
			artifact: {target: options.target, bytes: WasmEncoder.encode(module, scratch, plan)},
			runtimeTypeIds: runtimeTypeIds,
			reusedFunctions: unitCache == null ? 0 : unitCache.reusedFunctions
		};
	}
}

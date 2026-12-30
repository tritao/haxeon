package compiler.backend.wasm;

import compiler.ir.IrRuntimeFailure;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.backend.Backend;
import compiler.backend.Backend.BackendOptions;
import compiler.backend.Backend.BackendResult;
import compiler.core.InternalError;
import compiler.core.SourceAnchor.SourceAnchors;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.backend.wasm.lower.IrDynamicErasure;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.pipeline.IrStage;
import compiler.ir.pipeline.IrStage.IrStageList;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.backend.wasm.incremental.WasmPatch.WasmPatchArtifact;
import compiler.backend.wasm.incremental.WasmPatch.WasmPatchState;
import compiler.backend.wasm.incremental.WasmPatch;
import compiler.backend.wasm.gc.WasmGcModuleBuilder;
import compiler.backend.wasm.gc.WasmGcTargetIr;
import compiler.backend.wasm.linear.WasmLinearModuleBuilder;
import compiler.backend.wasm.linear.WasmLinearTargetIr;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
import runtime.ValueText;

/** First self-hosted Wasm backend: scalar lowering with explicit CFG fallback. */
class WasmBackend implements Backend {
	/**
	 * The whole-program passes a Wasm build runs before its module builder, in order. `logical` runs on the program the session
	 * gives the backend; the GC model then records its value-array lane shapes (`WasmGcValueArrayAccessors`), which need the
	 * logical nullable types, and `erased` runs after it. The target layer of each reference model then runs the passes that
	 * hand decisions (scalar ABI, closure adapters, field flattening) to its module builder (`WasmLinearTargetIr`,
	 * `WasmGcTargetIr`), and the builder emits that IR without rewriting it.
	 */
	public static final logical:IrStageList = new IrStageList("wasm-logical", [
		new IrStage(IrStructureAccess.LATE_STAGE, structureAccess),
		new IrStage("canonical-values", canonicalValues),
		new IrStage("array-factory", arrayFactory),
		new IrStage("strip-instrumentation", stripInstrumentation)
	]);

	/** After the lane shapes are recorded: Wasm boxes every nullable and holds a shared reference as any Dynamic, and dynamic calls get their adapters. */
	public static final erased:IrStageList = new IrStageList("wasm-erased", [
		new IrStage("dynamic-erasure", dynamicErasure),
		new IrStage("dynamic-calls", dynamicCalls)
	]);

	/**
	 * Wasm has no instruction for a structure field access, so each is expanded into the exact-record test, the access in place and
	 * the reader or writer call (`IrStructureAccess`, its late run).
	 */
	static function structureAccess(program:IrProgram, context:IrPipelineContext):IrProgram {
		var pass = new IrStructureAccess(program.objects, context.passScratch, null, true),
			result = program.copy();
		result.functions = IrFunctionStages.apply(IrStructureAccess.LATE_STAGE, pass, program.functions);
		if (pass.madeHelpers())
			IrRuntimeFailure.declare(result.natives);
		return result;
	}

	/**
	 * Every function with a body renumbered in the order its values first appear (`IrBodyBuilder.renumbered`): the Wasm passes
	 * order locals, root slots and the values they add by id, so their output then follows the code alone.
	 */
	static function canonicalValues(program:IrProgram, context:IrPipelineContext):IrProgram {
		var result = program.copy(), builder:Null<IrBodyBuilder> = null;
		for (index in 0...result.functions.length) {
			var body = result.functions[index].body;
			if (body == null)
				continue;
			if (builder == null)
				builder = new IrBodyBuilder();
			result.functions[index] = IrFunction.ofBody(IrBodyBuilder.renumbered(body, builder).freeze(false));
		}
		return result;
	}

	static function arrayFactory(program:IrProgram, context:IrPipelineContext):IrProgram
		return compiler.ir.passes.arrays.IrArrayFactory.physical(program);

	/** Profiler probes record nothing on Wasm yet. */
	static function stripInstrumentation(program:IrProgram, context:IrPipelineContext):IrProgram
		return compiler.ir.inspect.IrInstrumentation.strip(program);

	static function dynamicErasure(program:IrProgram, context:IrPipelineContext):IrProgram
		return IrDynamicErasure.run(program);

	static function dynamicCalls(program:IrProgram, context:IrPipelineContext):IrProgram
		return WasmDynamicCalls.run(program);

	public function new() {}

	public function compile(program:IrProgram, options:BackendOptions):BackendResult {
		return compileInternal(program, options, null, null).artifact;
	}

	/**
	 * Compiles `program` with an optional persisted per-function `unitCache`, returning the compilation and reuse count. With
	 * `audited`, the build's sources, a `@:noGc` function that allocates is an error (`WasmNoGcAudit`).
	 */
	public function compileWithCache(program:IrProgram, options:BackendOptions,
			unitCache:Null<compiler.query.StoredBackendUnits>, ?audited:SourceAnchors):WasmCompilation {
		return compileInternal(program, options, null, unitCache, audited);
	}

	/** Compile the initial live module and retain its actual target-level type identities. */
	public function compilePatchBase(program:IrProgram, options:BackendOptions):WasmPatchArtifact {
		var compiled = compileInternal(program, developmentOptions(options), null);
		return {
			bytes: compiled.artifact.bytes,
			manifest: WasmPatch.manifest(program),
			decision: Patch,
			changed: [for (fn in program.functions) fn.name],
			state: {
				abi: compiler.abi.RuntimeAbi.describe(IrDynamicErasure.run(program)),
				target: options.target,
				runtimeTypeIds: compiled.runtimeTypeIds
			}
		};
	}

	/**
	 * Builds a replacement Wasm patch artifact after the semantic ABI planner has
	 * confirmed that table publication is safe. The module remains self-contained
	 * for now so its runtime dependencies are validated by the same encoder as a
	 * full build; the filtered manifest is what the host publishes atomically.
	 */
	public function compilePatch(previous:WasmPatchState, program:IrProgram, changed:Array<String>,
			options:BackendOptions):WasmPatchArtifact {
		switch [previous.target, options.target] {
			case [HashLink, HashLink] | [Wasm32, Wasm32] | [Wasm64, Wasm64] | [WasmGc, WasmGc]:
			default: throw new InternalError("Wasm patch cannot change the runtime target");
		}
		var abi = compiler.abi.RuntimeAbi.describe(IrDynamicErasure.run(program)),
			decision = compiler.abi.PatchPlanner.plan(previous.abi, abi);
		switch decision {
			case Patch:
			default:
				throw new InternalError('Wasm patch rejected by semantic ABI: ${ValueText.of(decision)}');
		}
		var result = compileInternal(program, developmentOptions(options), changed);
		if (!result.runtimeTypeIds.compatibleWith(previous.runtimeTypeIds))
			throw new InternalError("Wasm patch rejected by runtime type identity: live type IDs changed");
		return {
			bytes: result.artifact.bytes,
			manifest: WasmPatch.manifest(program, changed),
			decision: decision,
			changed: changed.copy(),
			state: {abi: abi, target: options.target, runtimeTypeIds: result.runtimeTypeIds}
		};
	}

	/** Patch modules are development artifacts regardless of the ordinary build mode. */
	static function developmentOptions(options:BackendOptions):BackendOptions
		return {
			target: options.target, debugNames: options.debugNames, developmentMetadata: true,
			importMemory: options.importMemory, sharedMemory: options.sharedMemory, memoryBase: options.memoryBase,
			memoryContract: options.memoryContract, wasmMemoryStats: options.wasmMemoryStats,
			wasmGcAllocationCount: options.wasmGcAllocationCount, wasmGcStress: options.wasmGcStress,
			wasmRuntimeNeutral: options.wasmRuntimeNeutral, wasmLegacyExceptions: options.wasmLegacyExceptions,
			wasmHostStacks: options.wasmHostStacks,
			checkReuse: options.checkReuse,
			exports: options.exports,
			wasmLinearRuntime: options.wasmLinearRuntime,
			standardLibrary: options.standardLibrary
		};

	function compileInternal(program:IrProgram, options:BackendOptions,
			patchChanged:Null<Array<String>>, ?unitCache:compiler.query.StoredBackendUnits,
			?audited:SourceAnchors):WasmCompilation {
		// Wasm currently uses dynamic boxes for all nullables; inline struct optionals must run before this erasure.
		// Profiler probes record nothing on wasm yet.
		var target = WasmTarget.forBackend(options.target, options.debugNames),
			passes = new IrPipelineContext(TargetProfile.wasm,
				target.referenceModel == Gc ? IrValueLaneTarget.WasmGc : IrValueLaneTarget.Wasm32);
		passes.options = new compiler.CompileOptions({checkReuse: options.checkReuse == true});
		program = logical.run(program, passes);
		// Capture lane shapes while nullable element/field types still retain their logical layout.
		var scalarAccessors = target.referenceModel == Gc
			? new compiler.backend.wasm.gc.WasmGcValueArrayAccessors(program) : null;
		if (scalarAccessors != null) program = scalarAccessors.program;
		program = erased.run(program, passes);
		if (scalarAccessors != null)
			return WasmGcModuleBuilder.compile(new WasmGcTargetIr(program, options, audited), options, patchChanged,
				scalarAccessors.accesses, unitCache);
		if (target.referenceModel == Linear32)
			return WasmLinearModuleBuilder.compile(new WasmLinearTargetIr(program, options, audited), options,
				patchChanged,
				target, unitCache);
		throw new InternalError("Wasm backend target " + ValueText.of(options.target) + " is not implemented yet");
	}
}

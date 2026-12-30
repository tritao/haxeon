package compiler.backend.wasm;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmCompilation;
import compiler.backend.wasm.linear.WasmLinearModuleBuilder;
import compiler.backend.wasm.linear.WasmLinearTargetIr;
import compiler.backend.wasm.lower.IrDynamicErasure;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
import compiler.compilation.BackendRegistry;
import compiler.compilation.BackendRegistry.BackendSessionCaches;
import compiler.compilation.BackendRegistry.DecodedBackendSession;
import compiler.compilation.BackendSession;
import compiler.compilation.WasmBackendSession;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrRuntimeFailure;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.pipeline.IrStage;
import compiler.ir.pipeline.IrStage.IrStageList;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.QueryDatabase;
import compiler.query.StoredBackendUnits;
import std.bytes.Bytes;

/**
 * Standalone `wasm32` linear-memory emitter with no dependency on the Wasm GC backend, HashLink, C, or `RuntimeAbi`.
 * Used by `Wasm32OnlyBackendRegistry` (e.g. `WebLspMain`) so dead backends are pruned naturally by reachability.
 */
class WasmLinearBackend {
	static final logical:IrStageList = new IrStageList("wasm-logical", [
		new IrStage(IrStructureAccess.LATE_STAGE, structureAccess),
		new IrStage("canonical-values", canonicalValues),
		new IrStage("array-factory", arrayFactory),
		new IrStage("strip-instrumentation", stripInstrumentation)
	]);

	static final erased:IrStageList = new IrStageList("wasm-erased", [
		new IrStage("dynamic-erasure", dynamicErasure),
		new IrStage("dynamic-calls", dynamicCalls)
	]);

	static function structureAccess(program:IrProgram, context:IrPipelineContext):IrProgram {
		var pass = new IrStructureAccess(program.objects, context.passScratch, null, true),
			result = program.copy();
		result.functions = IrFunctionStages.apply(IrStructureAccess.LATE_STAGE, pass, program.functions);
		if (pass.madeHelpers())
			IrRuntimeFailure.declare(result.natives);
		return result;
	}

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

	static function stripInstrumentation(program:IrProgram, context:IrPipelineContext):IrProgram
		return compiler.ir.inspect.IrInstrumentation.strip(program);

	static function dynamicErasure(program:IrProgram, context:IrPipelineContext):IrProgram
		return IrDynamicErasure.run(program);

	static function dynamicCalls(program:IrProgram, context:IrPipelineContext):IrProgram
		return WasmDynamicCalls.run(program);

	public static function compileWithCache(program:IrProgram, options:BackendOptions,
			unitCache:Null<StoredBackendUnits>, ?sources:compiler.core.SourceAnchor.SourceAnchors):WasmCompilation {
		var target = WasmTarget.forBackend(options.target, options.debugNames);
		if (target.referenceModel != Linear32)
			throw new InternalError('WasmLinearBackend only supports linear wasm32, not ${options.target}');
		var passes = new IrPipelineContext(TargetProfile.wasm, IrValueLaneTarget.Wasm32);
		passes.options = new compiler.CompileOptions({checkReuse: options.checkReuse == true});
		program = logical.run(program, passes);
		program = erased.run(program, passes);
		return WasmLinearModuleBuilder.compile(new WasmLinearTargetIr(program, options), options, null, target,
			unitCache);
	}
}

/** Backend registry enabling only linear `wasm32` compilation, with zero HL, C, Wasm-GC, or `RuntimeAbi` dependencies. */
class Wasm32OnlyBackendRegistry implements BackendRegistry {
	public static final instance:BackendRegistry = new Wasm32OnlyBackendRegistry();

	function new() {}

	public function createSession(target:BackendTarget, ?identityState:Bytes):DecodedBackendSession {
		if (identityState != null && identityState.length > 0)
			throw new InternalError("Live identity state is not supported in a wasm32-only session");
		return {
			moduleId: Bytes.alloc(16),
			backend: new WasmBackendSession(Wasm32, null, null, WasmLinearBackend.compileWithCache),
			publishedAbi: null,
			classIds: null,
			publicationTracking: false,
			acknowledgedRevision: 0,
			acknowledgedAbi: null,
			backendAvailable: false,
			compiledOnce: false,
			livePatching: false,
			rehydrationBaseline: null,
			typeState: null,
			specializationState: null
		};
	}

	public function sessionForTarget(target:BackendTarget, current:BackendSession):BackendSession
		return target == Wasm32 ? new WasmBackendSession(Wasm32, null, null, WasmLinearBackend.compileWithCache)
			: current;

	public function supportsTarget(target:BackendTarget):Bool
		return target == Wasm32;

	public function createSessionCaches(queries:QueryDatabase, stageMemos:IrStageMemos,
			functions:IrFunctionTable):Null<BackendSessionCaches>
		return new WasmOnlySessionCaches(queries, functions);

	public function exportIdentityState(compiler:compiler.CompilerBase):Bytes
		return Bytes.alloc(0);
}

private class WasmOnlySessionCaches implements WasmCacheProvider {
	public var storedWasmUnits(default, null):StoredBackendUnits;
	public var storedWasmManifest(default, null):compiler.backend.wasm.incremental.StoredWasmManifest;

	public function new(queries:QueryDatabase, functions:IrFunctionTable) {
		storedWasmUnits = queries.register(new StoredBackendUnits("wasm-units", true), Output);
		storedWasmManifest = queries.register(new compiler.backend.wasm.incremental.StoredWasmManifest(functions),
			Output);
	}

	public function registerWarmCaches():Void {}
	public function clearWarmCaches():Void {}
	public function clear():Void {}
	public function forgetUnit(key:Int):Void {}
}

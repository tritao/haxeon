package compiler;

import compiler.abi.PatchPlanner.AbiChange;
import compiler.compilation.BackendArtifact;
import compiler.compilation.BackendRegistry;
import compiler.compilation.CodegenBackendSession.CodegenBackendSessions;
import compiler.compilation.CompilationContext;
import compiler.compilation.CompilationPipeline;
import compiler.compilation.CompilationTransaction;
import compiler.core.CancellationToken;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import compiler.ir.Ir.IrProgram;
import runtime.ValueText;
import std.bytes.Bytes;
import std.time.Clock;

/** Artifacts, invalidation details, and publication metadata from a successful build. */
typedef BaseCompileResult = {
	/**
	 * The program the backends were given: for a plain HashLink build that is the emitted program, already pruned at the prune point of the
	 * pipeline (`IrEntryPrune`), so it has no function nothing reaches; a live or Wasm build's program is complete.
	 */
	final ir:IrProgram;

	/** What the backend emitted: a HashLink module with its identity and patch, or a Wasm module. */
	final artifact:compiler.compilation.BackendArtifact;

	final retyped:Array<String>;
	final invalidations:Array<compiler.semantic.Invalidation.InvalidatedArtifact>;
	final regenerated:Array<String>;
	/** The functions a live build lowered again that the running module has, by name. */
	final changedFunctions:Array<String>;
	final requiresReload:Bool;
	final reloadReasons:Array<AbiChange>;

	/** The modules of the compiled program (every module the frontend reached), sorted by name. */
	/** The native type descriptors of the typed program, for the `.descriptors` files beside the module. */
	final nativeTypeDescriptors:Array<compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData>;

	final moduleNames:Array<String>;

	/** No runtime publication is required; revision stays at the acknowledged baseline. */
	final unchanged:Bool;

	final revision:Int;

	/** The revision the artifact's patch applies to. */
	final baseRevision:Int;

	final metrics:BaseCompileMetrics;
}

/** Work and output-size counters measured for one compilation. */
typedef BaseCompileMetrics = {
	final allocationPhases:Array<compiler.core.AllocationMeter.PhaseAllocation>;
	final elapsedMs:Float;
	final transactionSnapshotMs:Float;
	final candidateSetupMs:Float;
	final frontendMs:Float;
	final frontendGraphMs:Float;
	final graphParseMs:Float;
	final graphDependencyMs:Float;
	final graphInitializationMs:Float;

	/** The functions the frontend typed: those an edit invalidated, or every one in a first build. */
	final frontendTypedFunctions:Int;

	/** Where the frontend's stages spent their time and allocation; null when the frontend did not run. */
	final frontendStages:Null<compiler.compilation.FrontendCompilation.FrontendStages>;

	/** What each IR pass allocated, for the timings line; empty when the build reused its pipeline and ran none. */
	final irPassCosts:Array<compiler.core.IrPassMeter.IrPassCost>;

	final semanticAssemblyMs:Float;
	final semanticAliasMs:Float;
	final semanticCanonicalizationMs:Float;
	final semanticContributionReuseMs:Float;
	final semanticContributionRebuildMs:Float;
	final semanticInvalidationMs:Float;
	final semanticAllocatedBytes:Float;
	final typingLoweringMs:Float;
	final analysisMs:Float;
	final declarationMs:Float;
	final shapeConnectionMs:Float;
	final signatureTypingMs:Float;
	final typerSetupMs:Float;
	final typerNoReturnMs:Float;
	final typerMetadataMs:Float;
	final typerClassBodiesMs:Float;
	final typerFunctionBodiesMs:Float;
	final typerGeneratedMs:Float;
	final bodyTransitionMs:Float;
	final typerAssemblyMs:Float;
	final finalizationTransitionMs:Float;
	final irGenerationMs:Float;
	final irAssemblyMs:Float;
	final abiPlanningMs:Float;
	final backendAssemblyMs:Float;
	final backendAssemblerCopyMs:Float;
	final backendCachePreparationMs:Float;
	final backendLoweringMs:Float;
	final backendPublicationMs:Float;
	final backendSnapshotMs:Float;
	final backendVerificationMs:Float;
	final backendMetadataMs:Float;
	final backendFunctionLoweringMs:Float;
	final backendDebugAssemblyMs:Float;
	final backendFinalizationMs:Float;
	final patchEncodingMs:Float;
	final finalizeMs:Float;
	final modules:Int;
	final retypedFunctions:Int;
	final invalidatedArtifacts:Int;

	/** How many bodies the build read to learn what they reach (`DemandedBodies`): one it types again and did not change is not among them. */
	final scannedBodies:Int;
	final invalidationReasons:Int;
	final regeneratedFunctions:Int;
	final changedFunctions:Int;
	final moduleFunctions:Int;
	final moduleNatives:Int;
	final patchBytes:Int;

	/** What an unchanged build reused: "none", "ir" (the final IR) or "ir+module" (the module as well), or "result" for a cached result. */
	final reuse:String;

	/** How many functions the module took from the last plain build's lowering instead of lowering them again. */
	final linkedFunctions:Int;

	/** How many of those were given other indices than they were lowered with. */
	final movedFunctions:Int;

	/** How many functions the per-function IR stages made rather than took from a session's memo (`IrStageMemos.rewrites`). */
	final stageRewrites:Int;

	/** What each IR stage looked at; null for a build that ran none in a session. */
	@:optional final stageVisits:Null<compiler.ir.reuse.IrStageVisits>;

	/** How many changes of declaration facts the build made (`DeclarationFacts.movedInBuild`): none for a no-op, restarted or not. */
	final factsMoved:Int;

	/** How many modules the build parsed (`CompilationContext.modulesParsed`). */
	final modulesParsed:Int;

	/** For a build of a session a query store loaded: how many of the bodies it held were decoded since, of how many. */
	@:optional final storedBodiesDecoded:Null<String>;

	/** For a session a query store started: how many of the modules it held the session restored rather than typed, of how many. */
	@:optional final storedModulesRestored:Null<String>;

	/** For a module written as sections: how many of them the build encoded, of how many, and how many came out changed. */
	@:optional final sectionsEncoded:Null<String>;
}

/**
 * A compiler that also builds: `CompilerBase` with the backends of `backendRegistry` emitting code. `Compiler` has every
 * backend; a host that needs one passes that registry alone, so that only it is linked (`WebLspMain`). Analysis-only hosts use
 * `CompilerBase`, which names no artifact.
 */
class CodegenCompiler extends CompilerBase {
	/** The input revision (`BuildInputs`) the cached result was built at. */
	var cachedCompileRevision = -1;
	var cachedCompileEntry:Null<String>;
	var cachedCompileSettings = "";
	public var cachedCompileResult(default, null):Null<BaseCompileResult>;

	public function new(stdlib:String, backendRegistry:BackendRegistry, ?identityState:Bytes,
			?ffiConfiguration:FfiConfiguration, ?stored:compiler.query.QueryStore.StoredQueries) {
		super(stdlib, backendRegistry, identityState, ffiConfiguration, stored);
	}

	public function compact(entryModule:String):BaseCompileResult {
		if (analysisOnly)
			throw new InternalError("an analysis-only session (Compiler.analysisOnly) does not build");
		sessionUsed = true;
		refreshInputs();
		var result = new CompilationTransaction(this, entryModule, null,
			CodegenBackendSessions.of(state.backend).compacting()).run();
		rememberCompile(entryModule, true, result);
		return result;
	}

	/** Compile a temporary Int-returning expression without changing this compiler. */
	public function compileExpressionInt(expression:String):BaseCompileResult {
		if (analysisOnly)
			throw new InternalError("an analysis-only session (Compiler.analysisOnly) does not build");
		sessionUsed = true;
		var candidate = candidateWithSource("__repl__.hx",
			'function __repl_value():Int { return $expression; } function main():Int { return __repl_value(); }',
			"__repl__"),
			startedAt = Clock.unixTime() * 1000.0;
		var result = try CompilationPipeline.compile(new CompilationContext(this, candidate), "__repl__", null,
			state.modules, startedAt, startedAt, startedAt) catch (error:Exception) {
				state.undoUntaken();
				throw error;
			}
		state.undoUntaken();
		return result;
	}

	public function compile(entryModule:String, ?token:CancellationToken, indexSemantics = true):BaseCompileResult {
		if (analysisOnly)
			throw new InternalError("an analysis-only session (Compiler.analysisOnly) does not build");
		sessionUsed = true;
		refreshInputs();
		var cached = cachedCompileResult,
			cachedEntry = cachedCompileEntry,
			settings = compileCacheKey(entryModule, indexSemantics ?? true);
		if (!publication.status().tracking
			&& !options.checkReuse
			&& cached != null
			&& cachedCompileRevision == state.queries.inputRevision
			&& cachedEntry != null
			&& cachedEntry == entryModule
			&& cachedCompileSettings == settings) {
			if (token != null)
				token.check();
			if (HostEnv.variable("HAXEON_EXPLAIN_INVALIDATION") != null)
				CompilationPipeline.explainInvalidation([], [], []);
			return {ir: cached.ir,
				// The module is the one the last build delivered; there is nothing to patch.
				artifact: switch cached.artifact {
					case HashLinkBuild(build): HashLinkBuild({
						module: build.module,
						functionIndices: build.functionIndices,
						runtimeIdentity: build.runtimeIdentity,
						patchBytes: null,
						sections: build.sections,
						buildId: build.buildId
					});
					case WasmBuild(build): WasmBuild(build);
					case HashLinkCBuild(build): HashLinkCBuild(build);
				},
					retyped: [],
					invalidations: [],
					regenerated: [],
					changedFunctions: [],
					requiresReload: false,
					reloadReasons: [],
					moduleNames: cached.moduleNames,
					nativeTypeDescriptors: cached.nativeTypeDescriptors,
					unchanged: true,
					baseRevision: cached.revision,
					revision: cached.revision,
					metrics: {
						allocationPhases: [],
						elapsedMs: 0.0,
						transactionSnapshotMs: 0.0,
						candidateSetupMs: 0.0,
						frontendMs: 0.0,
						frontendGraphMs: 0.0,
						graphParseMs: 0.0,
						graphDependencyMs: 0.0,
						graphInitializationMs: 0.0,
						frontendTypedFunctions: 0,
						frontendStages: null,
						irPassCosts: [],
						semanticAssemblyMs: 0.0,
						semanticAliasMs: 0.0,
						semanticCanonicalizationMs: 0.0,
						semanticContributionReuseMs: 0.0,
						semanticContributionRebuildMs: 0.0,
						semanticInvalidationMs: 0.0,
						semanticAllocatedBytes: 0.0,
						typingLoweringMs: 0.0,
						analysisMs: 0.0,
						declarationMs: 0.0,
						shapeConnectionMs: 0.0,
						signatureTypingMs: 0.0,
						typerSetupMs: 0.0,
						typerNoReturnMs: 0.0,
						typerMetadataMs: 0.0,
						typerClassBodiesMs: 0.0,
						typerFunctionBodiesMs: 0.0,
						typerGeneratedMs: 0.0,
						bodyTransitionMs: 0.0,
						typerAssemblyMs: 0.0,
						finalizationTransitionMs: 0.0,
						irGenerationMs: 0.0,
						irAssemblyMs: 0.0,
						abiPlanningMs: 0.0,
						backendAssemblyMs: 0.0,
						backendAssemblerCopyMs: 0.0,
						backendCachePreparationMs: 0.0,
						backendLoweringMs: 0.0,
						backendPublicationMs: 0.0,
						backendSnapshotMs: 0.0,
						backendVerificationMs: 0.0,
						backendMetadataMs: 0.0,
						backendFunctionLoweringMs: 0.0,
						backendDebugAssemblyMs: 0.0,
						backendFinalizationMs: 0.0,
						patchEncodingMs: 0.0,
						finalizeMs: 0.0,
						modules: cached.metrics.modules,
						retypedFunctions: 0,
						invalidatedArtifacts: 0,
						scannedBodies: 0,
						factsMoved: 0,
						modulesParsed: 0,
						invalidationReasons: 0,
						regeneratedFunctions: 0,
						changedFunctions: 0,
						moduleFunctions: cached.metrics.moduleFunctions,
						moduleNatives: cached.metrics.moduleNatives,
						patchBytes: 0,
						reuse: "result",
						linkedFunctions: 0,
						movedFunctions: 0,
						stageRewrites: 0
					}};
		}
		cached = null;
		cachedCompileResult = null;
		cachedCompileEntry = null;
		cachedCompileSettings = "";
		cachedCompileRevision = -1;
		var result = new CompilationTransaction(this, entryModule, token, null, indexSemantics).run();
		rememberCompile(entryModule, indexSemantics ?? true, result);
		return result;
	}

	function compileCacheKey(entryModule:String, indexSemantics:Bool):String {
		var backendKey = backendOptions == null ? "" : ValueText.of(backendOptions);
		return entryModule + "\n" + rootModules.join(",") + "\n" + (livePatching ? "1" : "0") + "\n"
			+ (developmentMetadata ? "1" : "0") + "\n" + liveFieldReserve + "\n" + (indexSemantics ? "1" : "0")
			+ "\n" + backendKey;
	}

	/**
	 * Keeps `result` for a compile of the same inputs (`compile`). A compiler that tracks publications never takes it, as each of
	 * its builds is a publication, so it keeps none: the result's IR and module are the build's.
	 */
	function rememberCompile(entryModule:String, indexSemantics:Bool, result:BaseCompileResult):Void {
		var tracking = publication.status().tracking;
		cachedCompileRevision = state.queries.inputRevision;
		cachedCompileEntry = tracking ? null : entryModule;
		cachedCompileSettings = tracking ? "" : compileCacheKey(entryModule, indexSemantics);
		cachedCompileResult = tracking ? null : result;
	}

	/** Forgets the cached result, so that only its other owners keep it. */
	public function dropCachedResult():Void {
		cachedCompileResult = null;
		cachedCompileEntry = null;
	}

	/** Estimated bytes retained by `cachedCompileResult`'s serialized sections, or 0 when none is cached. */
	public function cachedResultBytes():Int {
		var cached = cachedCompileResult;
		if (cached == null)
			return 0;
		return switch cached.artifact {
			case HashLinkBuild(build): build.sections.length;
			case WasmBuild(build): build.bytes.length;
			case HashLinkCBuild(_): 0;
		};
	}
}

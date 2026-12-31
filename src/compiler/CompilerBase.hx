package compiler;

import compiler.abi.PatchPlanner;
import compiler.compilation.BackendRegistry;
import compiler.compilation.BackendRegistry.BackendAbiBaseline;
import compiler.abi.PatchPlanner.AbiChange;
import compiler.abi.PatchPlanner.PatchDecision;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.compilation.AnalysisTransaction;
import compiler.compilation.BackendArtifact;
import compiler.compilation.BackendSession;
import compiler.compilation.CompilationContext;
import compiler.compilation.CompilationPipeline;
import compiler.compilation.CompilationTransaction;
import compiler.compilation.CompilerPublication;
import compiler.compilation.CompilerPublication.PublicationStatus;
import compiler.compilation.CompilerPublication.ReconnectDecision;
import compiler.compilation.CompilerPublication.ReconnectReason;
import compiler.compilation.FrontendCompilation;
import compiler.compilation.SessionState;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.ffi.FfiRegistry;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.modules.ModuleGraph;
import compiler.modules.ModulePath;
import compiler.modules.ModuleSourceLoader;
import compiler.modules.ModuleState;
import compiler.runtime.NativeRegistry;
import compiler.runtime.NativeRegistry.NativeDefinition;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.semantic.SemanticWorkspace;
import compiler.syntax.ConditionalCompilation;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRegistry;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.Typer;
import compiler.types.Typer.TyperPhaseMetrics;
import std.bytes.Bytes;
import std.time.Clock;
import compiler.core.HostEnv;
import runtime.ValueText;

/** Public alias for a host-native declaration accepted by the compiler. */
typedef BaseNativeFunction = NativeDefinition;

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

/** Non-mutating validation outcome for a prospective source update. */
typedef BaseValidationResult = {
	final valid:Bool;
	final diagnostic:Null<Diagnostic>;
}

/** Semantic analysis completed without runtime artifact assembly or publication. */
typedef BaseAnalysisResult = {
	final moduleNames:Array<String>;
	final retyped:Array<String>;
	final diagnosticModules:Array<String>;
	final elapsedMs:Float;

	/**
	 * The locals whose type nothing fixed (`TypedProgram.unboundLocals`): in a compiler that keeps a session, of every body of the
	 * program and every body it checked alone, which their modules keep (`ModuleUnit.lintFacts`), whether this analysis typed them
	 * or an earlier build did; otherwise of the bodies this analysis typed. The other lint facts below are the same.
	 */
	final unboundLocals:Array<compiler.types.TypedAst.UnboundLocal>;

	/** The `throw`s whose value is not statically a haxe.Exception (`TypedProgram.nonExceptionThrows`). */
	final nonExceptionThrows:Array<compiler.types.TypedAst.NonExceptionThrow>;

	/** The lambdas whose block ends in an expression (`TypedProgram.lambdaTrailingValues`). */
	final lambdaTrailingValues:Array<compiler.types.TypedAst.LambdaTrailingValue>;

	/** In-place field mutations on anonymous structural types (`TypedProgram.typedefMutations`). */
	final typedefMutations:Array<compiler.types.TypedAst.TypedefMutation>;

	/** Discarded `std.Result` values in statement or contextual-void position (`TypedProgram.discardedResults`). */
	final discardedResults:Array<compiler.types.TypedAst.DiscardedResult>;

	/** Unclosed freshly-owned `std.Disposable` locals (`TypedProgram.unclosedDisposables`). */
	final unclosedDisposables:Array<compiler.types.TypedAst.UnclosedDisposable>;

	/** Unreleased `std.thread.Mutex.acquire()` calls (`TypedProgram.mutexDeferReleases`). */
	final mutexDeferReleases:Array<compiler.types.TypedAst.MutexDeferRelease>;

	/** The analyzed modules' variables and functions named through their module's name (AliasTable.ModuleNamespaceUse). */
	final moduleNamespaceUses:Array<compiler.semantic.AliasTable.ModuleNamespaceUse>;

	/**
	 * The bodies this analysis typed for their errors alone, which its typed program does not keep (`TypingMetrics.CheckedBody`):
	 * an abstract's member nothing calls, a generic body, an interface's default. Kept when the analysis indexes semantics.
	 */
	final checkedBodies:Array<compiler.types.TypedAst.TypedFunction>;

	/** How many functions the frontend typed during this analysis. */
	@:optional final frontendTypedFunctions:Int;

	/** For an analysis on a compiler started from a build cache: how many stored modules were restored, of how many. */
	@:optional final storedModulesRestored:Null<String>;

	/**
	 * The modules every program of this compiler has, whatever its roots: those typing can call although no source names them, and
	 * the shared helpers'. With these and its roots' dependencies, a program a wider analysis typed is known (`Compiler.programOf`).
	 */
	@:optional final impliedModules:Array<String>;
}

/** What an analysis (`Compiler.analyze`) is for. A field left out takes the default an editor's analysis has. */
typedef BaseAnalysisRequest = {
	/** Fail, as a build fails, when the program has no executable entry point. False by default. */
	final ?requireEntry:Bool;

	/** Modules typed with the entry for this analysis only, beside `rootModules`. */
	final ?roots:Array<String>;

	/** Build the semantic models an editor reads, as for `compile`; a check that only reports errors needs none. True by default. */
	final ?indexSemantics:Bool;

	/**
	 * The caller lowers the typed program itself (`Frontend`), so what lowering calls is typed with it, as a build types it
	 * (`DemandedBodies`). False by default.
	 */
	final ?lowers:Bool;

	/**
	 * Go on past missing modules and unknown types or variables, typing them as `Dynamic` and recording them as diagnostics
	 * instead of failing the analysis. False by default.
	 */
	final ?tolerateUnresolved:Bool;

	/**
	 * Keep the program when only function bodies fail, with their signatures standing for them (`compiler.compilation.FailedBodies`),
	 * so that the next analysis types the changed and failed bodies alone. The analysis still fails, with the errors. Nothing is
	 * tolerated, so the errors are a check's. For an editor's analysis in a session that builds nothing. False by default.
	 */
	final ?keepsFailedBodies:Bool;

	/**
	 * The modules whose typed bodies this analysis indexes into their semantic models (`SemanticIndex.indexTypedFunction`), or
	 * whose bodies its caller reads (`readsBodies`), or null for every module it types. Null by default.
	 */
	final ?indexedBodyModules:Map<String, Bool>;

	/**
	 * A session's first analysis types the declarations of the whole program but, of the function bodies, only those of
	 * `indexedBodyModules` (and the constructors and the entry point): an editor shows the open files before the rest is typed.
	 * The modules left (`ModuleState.deferredBodies`) are typed by the next full analysis. Ignored without
	 * `indexedBodyModules`, by a later analysis, and by a program with a `@:noGc` function, whose audit reads every body.
	 * False by default.
	 */
	final ?defersBodies:Bool;

	/**
	 * Parse closed imports as headers on a deferring editor request, including warm analyses.
	 * Defaults to defersBodies (false) for callers that previously opted in with that flag alone.
	 * Pass false to defer typing while parsing the full graph.
	 */
	final ?headerOnlyClosedImports:Bool;

	/**
	 * Type a module that does not parse as the parser repairs it (`Parser.parseProgramRecovering`), for the editor to index what
	 * typing finds there; the analysis still fails, with the module's syntax errors. False by default.
	 */
	final ?repairsSyntax:Bool;

	/**
	 * The caller reads the typed bodies of `indexedBodyModules` itself, without semantic models (`compiler.semantic.EditorModels`),
	 * as an analysis that indexes semantics reads them: those a query store restored without bodies are typed again, and when
	 * typing fails it keeps what it typed of the bodies that failed (`TypingFailure.partial`) and the bodies it checked alone.
	 * False by default.
	 */
	final ?readsBodies:Bool;

	/**
	 * The caller describes the semantic program's declarations from their source text (`compiler.doc.ApiModelBuilder`: their doc
	 * comments and positions), so the analysis makes them from the text it analyses: it does not retype one module's bodies
	 * alone against the declarations of its text before (`AnalysisTransaction.tryFastAnalysis`). False by default.
	 */
	final ?describesDeclarations:Bool;

	/**
	 * The caller only checks diagnostics or serves editor queries over on-demand `EditorModels` (`haxeon check` without API
	 * descriptions, `CompilerServer.analyzeConnected` / `queryConnected`), and does not read program-wide lint results from the
	 * returned `BaseAnalysisResult`: allows `AnalysisTransaction.tryFastAnalysis` (no-op and single-file body-only fast paths) when
	 * `indexSemantics` is false. False by default.
	 */
	final ?fastCheck:Bool;

	/**
	 * Whether a program that types is then audited as its build audits it, and fails with the build's `E1038` errors for what the
	 * optimizer leaves on the heap in a `@:noGc` function (`compiler.compilation.NoGcCheck`): `haxeon check` and an editor. One that
	 * declares no such function costs a search of its new sources for the mark.
	 */
	final ?auditsNoGc:Bool;
}

/**
 * Persistent incremental compiler and owner of all module and backend state.
 * Compilation is transactional: failed edits do not replace published artifacts.
 */
@:allow(compiler.compilation.CompilationTransaction)
@:allow(compiler.compilation.AnalysisTransaction)
@:allow(compiler.compilation.CompilationContext)
@:allow(compiler.compilation.NoGcCheck)
@:allow(compiler.compilation.NoGcEnums)
@:allow(compiler.compilation.NoGcScope)
class CompilerBase {
	public final backendRegistry:BackendRegistry;
	/**
	 * What the builds own (`SessionState`): the modules, the types, the caches of the last build and the backend. A build works on a
	 * copy and replaces this state with it when it succeeds; a rejected publication puts back the state it was built from.
	 */
	public var state(default, null):SessionState;

	public var modules(get, never):Map<String, ModuleState>;
	public var semanticWorkspace(get, never):SemanticWorkspace;
	public var types(get, never):TypeRegistry;

	/** Last successfully assembled typed program; failed edits never replace it. */
	public var lastTypedProgram(get, never):Null<TypedProgram>;

	/**
	 * What this compiler keeps for its next build (`SessionScope`), as its last taken build left it: empty when its compiles keep no
	 * session (`CompileOptions.keepSession` off), as those never reach it (`CompilationContext.session`).
	 */
	public var sessionScope(get, never):compiler.compilation.SessionScope;

	public var pipelineSnapshot(get, never):Null<compiler.compilation.PipelineSnapshot>;
	public var backend(get, never):BackendSession;
	public var configurationIdentity(default, null):String = "default";

	var configurationScopeIdentity:String = "default";
	var defines:Map<String, String> = [];

	/** The backend the `target` define selects, parsed once by `configure`; HashLink when there is none. */
	public var backendTarget(default, null):BackendTarget = HashLink;

	var exportedFunctions:Array<String> = [];

	/**
	 * Whether backend assembly keeps its append-only history between compiles. Live sessions need it: patches
	 * address the running module by stable slots, symbol indices and function ids. Defaults to false so plain
	 * compiles assemble from a fresh assembler and produce a module that is a function of the source alone (never
	 * carrying dead functions, strings or ids from earlier revisions); resuming from `identityState` enables it
	 * automatically. Frontend caches stay incremental either way.
	 */
	public var livePatching = false;

	/**
	 * A session that only analyses (the language server's): its typings make no IR objects for classes, structures and
	 * closures, which only a build lowers with, and which the session would keep. It cannot build (`compile` and
	 * `compileExpressionInt` throw): a build would take its typed functions as typed without the objects they made. Locked once
	 * the first transaction runs.
	 */
	public var analysisOnly(default, set):Bool = false;

	var sessionUsed = false;

	function set_analysisOnly(value:Bool):Bool {
		if (sessionUsed && value != analysisOnly)
			throw new InternalError("Compiler.analysisOnly cannot change after the first compilation or analysis");
		return analysisOnly = value;
	}

	/** Emit metadata used by development tooling in addition to runtime data. */
	public var developmentMetadata = true;

	/**
	 * Meter each IR pass: its time, its allocation and the functions it read, made and dropped (`IrPassMeter`), for the pass
	 * reports a request at `--verbosity=diagnostic` prints. Off, a build pays nothing for them.
	 */
	public var meterPasses = false;

	/**
	 * The directory a C build's files go to, when the backend may write each one there as it makes it instead of holding every
	 * text until the build is done: a compile that keeps no session (`CBackendSession`). Its artifact's files then hold no text.
	 */
	public var cDirectory:Null<String> = null;

	/**
	 * Release tokens, ASTs, semantic models and canonical declarations once typing finishes even when `options.keepSession` is on
	 * (a one-shot `--query-store` build, `CompilerDriver.compileOnce`, whose store only persists typed products and IR memos).
	 * Fed into `BuildRetentionPolicy.releaseSyntaxAfterTables`.
	 */
	public var releaseSyntaxAfterTyping = false;

	/**
	 * Set by the caller of a build that keeps a session for its compilation units alone (`CompilerDriver.compileOnce`): saves the
	 * units of the state it is given, once the build has made the functions and tables its IR is assembled from. The session ends
	 * there (`CompilationContext.endSession`), before the passes hold the whole program again.
	 */
	public var savesUnitsAfterTables:Null<(compiler.compilation.SessionState) -> Void> = null;

	/**
	 * When true, IR lowering runs eagerly instead of on-demand (`IrDemandWalk`) so post-build compilation unit capture
	 * (`CompilerSession.saveUnitCache`) persists complete `.hxcu` units with IR for every function.
	 */
	public var eagerUnitLowering = false;

	/**
	 * Reserved slots a live HashLink build gives each object (see `HlDeclarationLower.reservedSlots`): how many fields a session can
	 * add to one class before the edit needs a reload, which lays the slots out afresh. Each costs a pointer per instance.
	 */
	public var liveFieldReserve = 4;

	/**
	 * What the request asks of the backend besides the program (Wasm memory, exports, allocator options), set per request like
	 * `livePatching`; null for the target's defaults. The HashLink backend reads its options from the fields above.
	 */
	public var backendOptions:Null<compiler.backend.Backend.BackendOptions> = null;

	/**
	 * The passes and self-checks of the compiles this session runs, as its request states them (`CompileOptions`). Other
	 * options make the next compile build again, as a source edit does; the caches below it key their entries by them.
	 */
	public var options(default, set):CompileOptions = new CompileOptions();

	function set_options(value:CompileOptions):CompileOptions {
		state.inputs.setOptions(value.key());
		if (value.scriptModule != options.scriptModule) {
			// Both modules need to be parsed again when their grammar changes.
			for (name in [options.scriptModule, value.scriptModule]) {
				var module = name == null ? null : writableModule(name);
				if (module != null)
					module.render(module.source);
			}
		}
		return options = value;
	}

	final graph = new ModuleGraph();
	var graphDirty = false;
	var sourceLoader = new ModuleSourceLoader();
	final moduleId:Bytes;

	final natives:NativeRegistry;

	/** The FFI interfaces and projections this compiler was given (`addFfiInterface`, `addFfiProjection`). */
	public final ffi:FfiRegistry;

	/** The standard library this compiler was made with. */
	final standardLibrary:String;

	/** The build's audit of `@:noGc` functions for this compiler's analyses (`BaseAnalysisRequest.auditsNoGc`). */
	public var noGcCheck(get, never):compiler.compilation.NoGcCheck;

	var madeNoGcCheck:Null<compiler.compilation.NoGcCheck> = null;

	function get_noGcCheck():compiler.compilation.NoGcCheck
		return madeNoGcCheck ?? (madeNoGcCheck = new compiler.compilation.NoGcCheck(this));

	final publication = new CompilerPublication();

	/**
	 * The module sources of the states the session could return to when it last took a build (`heldSourcesNow`). Spans name a
	 * file by a process-wide id (`SourceSpan`), so a version of a file nothing holds any more keeps its text until it is retired.
	 */
	var heldSources = new runtime.ObjectMap<SourceFile, Bool>();
	/** The input revision (`BuildInputs`) the cached result was built at. */
	var cachedCompileRevision = -1;
	var cachedCompileEntry:Null<String>;
	var cachedCompileSettings = "";
	public var cachedCompileResult(default, null):Null<BaseCompileResult>;

	/** Whether the store this compiler was made with was loaded: one of another identity or version is not (`QueryDatabase.load`). */
	public var storeLoaded(default, null) = false;

	/** A compiler starts with the compiler intrinsics: lowering emits them and std calls them by name. */
	/**
	 * A compiler of the standard library at `stdlib`: the SDK's (`project.Sdk.stdlib`), or the checkout's for its tools
	 * and tests. Every program has it, since the built-in types' methods are declared there (ADR 0020). With `stored`, its query
	 * database starts from that store (ADR 0025), loaded before anything is set or computed, and `storeLoaded` says whether it was.
	 */
	public function new(stdlib:String, backendRegistry:BackendRegistry, ?identityState:Bytes,
			?ffiConfiguration:FfiConfiguration, ?stored:compiler.query.QueryStore.StoredQueries) {
		this.backendRegistry = backendRegistry;
		natives = new NativeRegistry(compiler.runtime.CompilerIntrinsics.configuration());
		standardLibrary = stdlib;
		var decoded = backendRegistry.createSession(HashLink, identityState);
		moduleId = decoded.moduleId;
		state = new SessionState(new TypeRegistry(decoded.typeState),
			new GenericSpecializationRegistry(decoded.specializationState), decoded.backend, null, backendRegistry);
		state.publishedAbi = decoded.publishedAbi;
		state.classIds = decoded.classIds;
		if (decoded.publicationTracking)
			publication.enable(decoded.acknowledgedRevision, decoded.acknowledgedAbi, decoded.backendAvailable);
		if (decoded.compiledOnce)
			state.compiledOnce = true;
		if (decoded.livePatching)
			livePatching = true;
		var rehydrationBaseline = decoded.rehydrationBaseline;
		if (stored != null) {
			if (stored.shifted)
				shiftIdentityTables(state);
			storeLoaded = state.queries.load(stored.identity, stored.segments, stored.prefixMatch,
				stored.independentSegments);
			state.storedModules.required = stored.required;
		}
		state.inputs.setOptions(options.key());
		ffi = new FfiRegistry(projectedFfiModule, removedFfiModule);
		if (rehydrationBaseline != null)
			beginRehydration(rehydrationBaseline);
		// In the order a new session registers them (`CompilerSession.prepare`): projections first, so each interface is
		// projected once, with its profile.
		if (ffiConfiguration != null) {
			for (source in ffiConfiguration.projectionSources())
				ffi.registerProjection(source.path, source.text);
			for (source in ffiConfiguration.interfaceSources())
				ffi.registerInterface(source.path, source.text);
		}
		sourceLoader.addStandardLibraryRoot(stdlib);
		state.inputs.addSourceRoot("standard:" + stdlib);
	}

	public function exportIdentityState():Bytes
		return backendRegistry.exportIdentityState(this);

	public function enablePublicationTracking():Void {
		publication.enable();
	}

	public function publicationStatus():PublicationStatus
		return publication.status();

	/** The module's Base64-encoded 16-byte runtime identity, as `.live.full` and `LiveRefusal` record it. */
	public function moduleIdentity():String
		return std.encoding.Base64.encode(moduleId);

	public function reconcileRuntime(runtimeModuleId:Bytes, runtimeRevision:Int):ReconnectDecision {
		if (runtimeModuleId.length != moduleId.length || runtimeModuleId.compare(moduleId) != 0)
			return ReloadDomain(ModuleIdentityMismatch);
		return publication.reconcile(runtimeRevision);
	}

	function beginRehydration(baseline:Map<String, Bytes>):Void {
		state.rehydrationBaseline = baseline;
	}

	public function acknowledgePublication(revision:Int):Void {
		publication.acknowledge(revision, livePatching);
		var oldest = publication.oldestSnapshot();
		state.queries.keepRollbackTo(oldest != null ? oldest.committed : state.committed);
		retireSupersededSources();
	}

	public function rejectPublication(revision:Int):Void
		restore(publication.reject(revision).snapshot);

	/**
	 * Returns to the state the module had at `revision`, which the live host still runs after refusing the revisions published
	 * since, so the next build patches the module the host has. Their edits are still in the sources and come back in that
	 * build. False when the compiler no longer holds that state.
	 */
	public function retractPublication(revision:Int):Bool {
		if (!state.backend.supportsRetraction())
			return false;
		var latest = state.backend.liveRevision(),
			candidate = publication.retract(revision);
		if (candidate == null)
			return false;
		restore(candidate.snapshot);
		if (!state.backend.supportsRetraction())
			return false;
		state.backend = state.backend.continueAfterRetraction(latest);
		return true;
	}

	public function registerNative(name:String, library:String, symbol:String, arguments:Array<CompilerType>,
			result:CompilerType,
			?generatedFunctionDependencies:Array<String>):Void {
		if (state.compiledOnce)
			throw new InternalError("Native registrations are frozen after the first compilation");
		natives.registerNative(name, library, symbol, arguments, result, generatedFunctionDependencies);
	}

	public function nativeConfiguration():Array<BaseNativeFunction> {
		return natives.configuration();
	}

	/** Parse and register one immutable target-specific ABI interface before compilation (`FfiRegistry.registerInterface`). */
	public function addFfiInterface(path:String, source:String, ?parsed:compiler.ffi.hxi.HxiModel.HxiInterface):Void {
		if (state.compiledOnce)
			throw new InternalError("FFI interfaces are frozen after the first compilation");
		state.inputs.addFfiSource("interface", path, source);
		ffi.registerInterface(path, source, parsed);
	}

	/** Register Haxe-only naming policy without changing the generated ABI model. */
	public function addFfiProjection(path:String, source:String):Void {
		if (state.compiledOnce)
			throw new InternalError("FFI projections are frozen after the first compilation");
		state.inputs.addFfiSource("projection", path, source);
		ffi.registerProjection(path, source);
	}

	/**
	 * A module the FFI registry projected from an interface: a source update. One with no text changes nothing beyond the
	 * interface's registration, which is an input of its own. It is package code: generated from an interface, which a session
	 * never changes.
	 */
	function projectedFfiModule(path:String, source:String):Void
		if (!source.isEmpty())
			update(path, source, null, null, true);

	function removedFfiModule(path:String):Void
		remove(path);

	/** Modules compiled with every entry, whatever it imports: what a host calls into (runtime.wasm.HostError). */
	public final rootModules:Array<String> = [];

	/** Compiles a loaded module with every entry, so its exposed functions reach the output. */
	public function addRootModule(name:String):Void
		if (rootModules.indexOf(name) < 0)
			rootModules.push(name);

	/**
	 * Makes the semantic models an editor reads on demand from now on (`compiler.semantic.EditorModels`), for a session whose
	 * analyses make none (`BaseAnalysisRequest.indexSemantics` off), lexed under this compiler's defines.
	 */
	public function enableEditorModels():Void
		state.editorModels.enable(defines);

	/** Each define this compiler's code is read under, with its value, as conditional compilation reads them. */
	public function defineValues():Map<String, String>
		return defines.copy();

	/**
	 * The module `name` for a tool to read its declarations: the build's, or else read through a private loader, so the
	 * build's modules and lookup caches are as they were (as `ModuleSourceLoader.visitSources` reads).
	 */
	public function readModule(name:String):Null<ModuleState>
		return modules.exists(name) ? modules.get(name) : sourceLoader.copy().load(name, []);

	/**
	 * Visits each source of the configured roots whose text `matches`, a module the build never loaded included, leaving the
	 * build's modules and lookup caches as they were (`ModuleSourceLoader.visitSources`).
	 */
	public function visitSources(matches:(String) -> Bool, visit:(ModuleState) -> Void):Void
		sourceLoader.visitSources(matches, visit);

	/** Every source root that holds the module `name`, whichever the build read it from (`ModuleSourceLoader.holding`). */
	public function rootsHolding(name:String):Array<compiler.modules.ModuleSourceLoader.HeldModule>
		return sourceLoader.holding(name);

	/** Loads a stdlib module a host calls into, as the stdlib it is, and compiles it with every entry. */
	public function addHostModule(name:String):Void {
		sourceLoader.load(name, modules);
		addRootModule(name);
	}

	/** Host-visible signatures are layout inputs, not just late backend export names. */
	public function setExportedFunctions(names:Array<String>):Void {
		if (sameExportedFunctions(names, exportedFunctions))
			return;
		var next = names.copy();
		std.Comparison.sort(next);
		var unique:Array<String> = [];
		for (name in next)
			if (unique.length == 0 || unique[unique.length - 1] != name)
				unique.push(name);
		if (sameExportedFunctions(unique, exportedFunctions))
			return;
		exportedFunctions = unique;
		state.inputs.setExports(unique);
	}

	static function sameExportedFunctions(first:Array<String>, second:Array<String>):Bool {
		if (first.length != second.length)
			return false;
		for (index in 0...first.length)
			if (first[index] != second[index])
				return false;
		return true;
	}

	/**
	 * Add a filesystem root whose modules are loaded on demand during resolution; `dependency` when it holds a dependency's
	 * sources, which are package code (`ModuleState.packageCode`).
	 */
	public function addSourceRoot(path:String, dependency = false):Void {
		sourceLoader.addRoot(path, dependency);
		state.inputs.addSourceRoot("source:" + path);
	}

	/** Add a package-scoped source root for a resolved local dependency. */
	public function addPackageSourceRoot(packageName:String, path:String, dependency = false):Void {
		sourceLoader.addPackageRoot(packageName, path, dependency);
		state.inputs.addSourceRoot("package:" + packageName + "=" + path);
	}

	/** Configures demand-driven workspace source providers on this compiler's `ModuleSourceLoader`. */
	public function setLazySources(load:Null<(String) -> Null<{path:String, text:String, physicalPath:Null<String>}>>,
			packageModules:Null<(String) -> Array<String>>,
			allModules:Null<() -> Array<String>>):Void {
		sourceLoader.lazySourceProvider = load;
		sourceLoader.lazyPackageProvider = packageModules;
		sourceLoader.lazyAllModulesProvider = allModules;
	}

	/**
	 * Loads every module the standard library holds for this compiler's target, which no entry reaches in full, and returns their
	 * names, sorted. The Wasm host's interface (`runtime.wasm`) is the standard library's only on a Wasm target, which generates
	 * the host modules it imports (`CompilerSession.hostInterfaces`).
	 */
	public function loadStandardLibrary():Array<String> {
		// A module that is not available for this target says so with an `#error` (std.process on Wasm, the Wasm host's
		// modules elsewhere); the standard library for the target is the rest.
		var names = sourceLoader.standardModuleNames(source -> !ConditionalCompilation.stops(source, defines));
		for (name in names)
			sourceLoader.load(name, modules);
		return names;
	}

	public function compact(entryModule:String):BaseCompileResult {
		if (analysisOnly)
			throw new InternalError("an analysis-only session (Compiler.analysisOnly) does not build");
		sessionUsed = true;
		refreshInputs();
		var result = new CompilationTransaction(this, entryModule, null, state.backend.compacting()).run();
		rememberCompile(entryModule, true, result);
		return result;
	}

	/**
	 * An explicit module identity keeps a standalone file's directory out of its package. `packageCode`: the file is a
	 * dependency's (`ModuleState.packageCode`).
	 */
	public function update(path:String, source:String, ?moduleName:String, ?physicalPath:String,
			packageCode = false):ModuleState {
		var name = moduleName == null ? ModulePath.fromFile(path) : moduleName;
		var isStandardLibrarySource = false;
		// A file for a module an editor's analysis had a placeholder for (`ModuleReachability.placeholder`) enters as a new module.
		var known = modules.get(name);
		if (known != null && compiler.modules.ModuleReachability.isPlaceholder(known)) {
			// As `remove` would: what was typed against it is typed again.
			state.removedModules.set(name, known);
			modules.remove(name);
			state.declarationOwners.release(name);
		}
		var current = modules.get(name);
		if (current != null) {
			if (Paths.equals(current.source.path, path)) {
				if (current.loadedText == source && Paths.equals(current.source.physicalPath, physicalPath ?? path))
					return current;
				isStandardLibrarySource = current.source.isStandardLibrarySource;
			}
		}
		if (!isStandardLibrarySource)
			isStandardLibrarySource = sourceLoader.isStandardLibraryFile(physicalPath ?? path);
		var file = new SourceFile(path, source, isStandardLibrarySource, physicalPath);
		var state:ModuleState;
		if (current != null) {
			state = publication.oldestSnapshot() != null ? {
				var copy = current.copy();
				modules.set(name, copy);
				copy;
			} : current;
			state.update(file);
		} else {
			state = new ModuleState(name, file);
			modules.set(name, state);
			this.state.moduleSetChanges.push(name);
		}
		state.packageCode = packageCode || isStandardLibrarySource;
		this.state.inputs.setSource(name, file);
		return state;
	}

	/** Refresh a lazily loaded module without deriving its name from its absolute source path. */
	public function refreshLoadedSource(name:String, source:String):Void {
		var state = modules.get(name);
		if (state == null)
			throw new InternalError('Cannot refresh unloaded module "$name"');
		if (state.loadedText != source) {
			var target = writableModule(name);
			if (target == null)
				return;
			target.update(new SourceFile(target.source.path, source, target.source.isStandardLibrarySource,
				target.source.physicalPath));
			this.state.inputs.setSource(name, target.source);
		}
	}

	/** Remove a source module and invalidate graph/cached compilation state. */
	public function remove(path:String):Bool
		return removeModule(ModulePath.fromFile(path));

	/**
	 * Removes the module `name`, whose file left the program: what read it resolves its names again and is typed again, as a
	 * build without the file would type it (`SessionState.moduleSetChanges`, `SessionState.removedModules`).
	 */
	public function removeModule(name:String):Bool {
		var removed = modules.get(name);
		if (removed == null)
			return false;
		state.removedModules.set(name, removed);
		modules.remove(name);
		state.moduleSetChanges.push(name);
		state.declarationOwners.release(name);
		graphDirty = true;
		state.inputs.removeSource(name);
		return true;
	}

	/** Change semantic build context and invalidate every source-derived cache. */
	public function configure(identity:String, scopeIdentity:String, values:Array<String>):Void {
		if (identity == configurationIdentity)
			return;
		var nextDefines = ConditionalCompilation.defineMap(values),
			targetName = nextDefines.get("target");
		// A named target brings its own defines (`wasm` for wasm32, `hl` and `sys` for HashLink): code typed without them takes
		// another target's form of the standard library (a HashLink `std.thread.Mutex`, with its natives) than the backend lowers.
		if (targetName != null)
			for (name => value in ConditionalCompilation.defineMap(BackendTargets.defines(targetName)))
				if (!nextDefines.exists(name))
					nextDefines.set(name, value);
		var changed:Map<String, Bool> = [];
		for (name => value in defines)
			if (nextDefines.get(name) != value)
				changed.set(name, true);
		for (name => value in nextDefines)
			if (defines.get(name) != value)
				changed.set(name, true);
		var scopeChanged = scopeIdentity != configurationScopeIdentity;
		configurationIdentity = identity;
		configurationScopeIdentity = scopeIdentity;
		defines = nextDefines;
		var target = BackendTargets.parse(nextDefines.get("target"));
		backendTarget = target == null ? HashLink : target;
		ffi.usePortableProfile(portableProfile());
		// The session's backend builds for the target; one that builds for another starts over.
		if (state.backend.backendTarget() != backendTarget)
			state.backend = backendRegistry.sessionForTarget(backendTarget, state.backend);
		for (module in modules) {
			var affected = scopeChanged;
			if (!affected)
				for (name in module.conditionalDefines)
					if (changed.exists(name)) {
						affected = true;
						break;
					}
			if (affected) {
				var target = writableModule(module.name);
				if (target != null)
					target.render(new SourceFile(target.source.path, target.source.text,
						target.source.isStandardLibrarySource, target.source.physicalPath));
			}
		}
		state.inputs.setConfiguration(identity, scopeIdentity);
		state.inputs.setTarget(isWasmTarget()
			? compiler.ir.pipeline.TargetProfile.wasm : compiler.ir.pipeline.TargetProfile.hashLink);
	}

	/** Update semantic state without assembling or publishing a runtime artifact, as `request` asks (an editor's, by default). */
	public function analyze(entryModule:String, ?token:CancellationToken,
			?request:BaseAnalysisRequest):BaseAnalysisResult {
		sessionUsed = true;
		refreshInputs();
		var asked:BaseAnalysisRequest = request ?? {},
			result = new AnalysisTransaction(this, entryModule, token, asked).run();
		if (asked.auditsNoGc == true) {
			var errors = noGcCheck.errors(entryModule, asked.roots ?? [], result.moduleNames, token);
			if (errors.length > 0) {
				// As a failed typing does, the errors stay on their modules, where an editor reads them.
				for (diagnostic in errors) {
					var found = moduleForPath(diagnostic.span.file.path),
						module = found == null ? null : writableModule(found.name);
					if (module != null)
						module.diagnostics = module.diagnostics.concat([diagnostic]);
				}
				throw new CompileError(errors[0], errors.slice(1));
			}
		}
		return result;
	}

	/**
	 * The modules an analysis from `roots` alone would have, of those the last analysis reached, sorted. `implied` is that
	 * analysis' `BaseAnalysisResult.impliedModules`.
	 */
	public function programOf(roots:Array<String>, implied:Array<String>):Array<String> {
		var pending = roots.concat(implied).concat(rootModules), seen:Map<String, Bool> = [], names:Array<String> = [];
		while (pending.length > 0) {
			var name = pending.pop();
			if (name == null || seen.exists(name))
				continue;
			seen.set(name, true);
			var state = modules.get(name);
			if (state == null)
				continue;
			names.push(name);
			for (dependency in state.dependencies)
				pending.push(dependency);
		}
		std.Comparison.sort(names);
		return names;
	}

	public function dependentModules(module:String):Array<String> {
		if (graphDirty) {
			graph.rebuild(modules);
			graphDirty = false;
		}
		return graph.dependents(module);
	}

	/**
	 * Whether an unsaved edit types: the frontend runs on a copy of the state with the edit, and the copy is dropped, so this
	 * compiler is left as it was. The edited file keeps the module name it has.
	 */
	public function validate(path:String, source:String, entryModule:String,
			?token:CancellationToken):BaseValidationResult {
		sessionUsed = true;
		var candidate = candidateWithSource(path, source, moduleNameOf(path));
		try {
			FrontendCompilation.run(new CompilationContext(this, candidate), entryModule, token, state.modules,
				Clock.unixTime() * 1000.0, false);
		} catch (error:Exception) {
			state.undoUntaken();
			if (error is CompileError)
				return {valid: false, diagnostic: (cast error: CompileError).diagnostic};
			throw error;
		}
		state.undoUntaken();
		return {valid: true, diagnostic: null};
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

	/** Looks up the loaded module for `path`, by compiler module path first and canonical source/physical path otherwise. */
	public function moduleForPath(path:String):Null<ModuleState> {
		var direct = modules.get(ModulePath.fromFile(path));
		if (direct != null)
			return direct;
		var target = Paths.key(path);
		for (module in modules) {
			var source = module.source;
			if (source.path == path || source.pathKey() == target)
				return module;
			var physical = source.physicalPath;
			if (physical != source.path && (physical == path || source.physicalPathKey() == target))
				return module;
		}
		return null;
	}

	/** The module a source file holds: the one loaded from it, under whatever name it was given, or the name its path gives. */
	function moduleNameOf(path:String):String {
		var found = moduleForPath(path);
		return found != null ? found.name : ModulePath.fromFile(path);
	}

	/** A copy of the state (`SessionState.copyForCandidate`) in which module `name` is `source`, as `update` would make it. */
	function candidateWithSource(path:String, source:String, name:String):SessionState {
		var candidate = state.copyForCandidate(), current = candidate.modules.get(name);
		if (current != null && compiler.modules.ModuleReachability.isPlaceholder(current)) {
			candidate.removedModules.set(name, current);
			candidate.modules.remove(name);
			candidate.declarationOwners.release(name);
			current = null;
		}
		if (current != null && current.source.path == path && current.loadedText == source)
			return candidate;
		var isStd = false;
		var physicalPath:Null<String> = null;
		if (current != null) {
			physicalPath = current.source.physicalPath;
			isStd = current.source.path == path && current.source.isStandardLibrarySource;
		}
		if (!isStd)
			isStd = sourceLoader.isStandardLibraryFile(physicalPath ?? path);
		var file = new SourceFile(path, source, isStd, physicalPath);
		if (current == null) {
			candidate.modules.set(name, new ModuleState(name, file));
			candidate.moduleSetChanges.push(name);
		} else {
			var module = current.copy();
			module.update(file);
			candidate.modules.set(name, module);
		}
		return candidate;
	}

	/**
	 * The warnings the given modules have from their last parse and successful typing, in module and source order, at the levels
	 * the warning rules give them (`CompileOptions.warnings`): one turned off or inside a `@:noWarning` declaration is left out,
	 * and one raised to `error` has error severity.
	 */
	public function warnings(moduleNames:Array<String>):Array<Diagnostic> {
		var result:Array<Diagnostic> = [];
		for (name in moduleNames) {
			var state = modules.get(name);
			if (state != null)
				for (diagnostic in state.diagnostics)
					if (diagnostic.severity.match(Warning)) {
						var leveled = leveledWarning(state, diagnostic);
						if (leveled != null)
							result.push(leveled);
					}
		}
		return result;
	}

	/** `diagnostic`, a warning of module `state`, at the level the rules give it, or null when it is off. */
	public function leveledWarning(state:ModuleState, diagnostic:Diagnostic):Null<Diagnostic> {
		var suppressions = state.warningSuppressions;
		if (suppressions != null && suppressions.suppresses(diagnostic.code, diagnostic.span.start))
			return null;
		return warningAtLevel(options.warnings, state.name, diagnostic);
	}

	/** `diagnostic`, a warning of module `module` its source does not suppress, at the level `rules` give it, or null when it is off. */
	public static function warningAtLevel(rules:Array<compiler.WarningRule>, module:String,
			diagnostic:Diagnostic):Null<Diagnostic> {
		return switch compiler.WarningRule.levelOf(rules, module, diagnostic.code) {
			case Off: null;
			case Warn: diagnostic;
			case Error: raiseToError(diagnostic);
		};
	}

	/** `diagnostic` with error severity, keeping its code, message, span, fixes, notes and import candidates. */
	static function raiseToError(diagnostic:Diagnostic):Diagnostic {
		var raised = new Diagnostic(diagnostic.code, diagnostic.message, diagnostic.span,
			DiagnosticSeverity.Error,
			diagnostic.fixes, diagnostic.unresolvedName);
		for (note in diagnostic.notes)
			raised.notes.push(note);
		for (path in diagnostic.importCandidates)
			raised.importCandidates.push(path);
		return raised;
	}

	/**
	 * Reports the given modules' warnings (`warnings`) through `report`, all at once and only when there are some, and throws the
	 * ones the rules raise to errors (or every emitted warning when `CompileOptions.warningsAsErrors` is true), which fail the
	 * compile as any error does.
	 */
	public function reportWarnings(moduleNames:Array<String>, report:(Array<Diagnostic>) -> Void):Void
		reportLeveled(warnings(moduleNames), report, options.warningsAsErrors);

	/**
	 * Reports, as `reportWarnings` does, the warnings a stored build result gave (`BuildResults.answer`), at the levels `rules`
	 * give them: a build the store answers has no compiler.
	 */
	public static function reportStoredWarnings(rules:Array<compiler.WarningRule>,
			stored:Array<{module:String, diagnostic:Diagnostic}>, report:(Array<Diagnostic>) -> Void,
			warningsAsErrors:Bool = false):Void {
		var leveled:Array<Diagnostic> = [];
		for (warning in stored) {
			var diagnostic = warningAtLevel(rules, warning.module, warning.diagnostic);
			if (diagnostic != null)
				leveled.push(diagnostic);
		}
		reportLeveled(leveled, report, warningsAsErrors);
	}

	static function reportLeveled(leveled:Array<Diagnostic>, report:(Array<Diagnostic>) -> Void,
			warningsAsErrors:Bool = false):Void {
		var shown:Array<Diagnostic> = [], errors:Array<Diagnostic> = [];
		for (warning in leveled)
			if (warning.severity.match(Warning)) {
				if (warningsAsErrors)
					errors.push(raiseToError(warning));
				else
					shown.push(warning);
			} else
				errors.push(warning);
		if (shown.length > 0)
			report(shown);
		if (errors.length > 0)
			throw new CompileError(errors[0], errors.slice(1));
	}

	/**
	 * Takes ids in every identity table a store's ids pass through, so that the load numbers each otherwise than the process that
	 * wrote the store did (`CompileOptions.shiftStoreIds`): the process-wide ones (symbols, types, anchors, positions, declaration
	 * ids) and the database's (facts, modules).
	 */
	static function shiftIdentityTables(state:compiler.compilation.SessionState):Void
		for (index in 0...SHIFTED_IDS) {
			var name = "$store-shift:" + index;
			compiler.ir.IrSymbol.of(name);
			compiler.ir.IrTypeIds.id(compiler.ir.Ir.IrType.Obj(compiler.core.Symbol.SymbolTable.intern(name)));
			var anchor = compiler.core.SourceAnchor.of(name, name).id;
			compiler.ir.IrPosition.make(true, anchor, index, index + 1, index, index, index, index + 1, false,
				null);
			compiler.types.DeclarationIndex.DeclarationId.of(name);
			state.declarationFacts.id(compiler.semantic.DeclarationFacts.FactAspect.Shape, name);
			state.inputs.moduleId(name);
		}

	static inline final SHIFTED_IDS = 7;

	/** Returns a writable `ModuleState` for `name`, copying first when publication snapshots may still reference it. */
	@:allow(compiler.compilation)
	function writableModule(name:String):Null<ModuleState> {
		var current = modules.get(name);
		if (current == null)
			return null;
		if (publication.oldestSnapshot() != null) {
			var copy = current.copy();
			modules.set(name, copy);
			return copy;
		}
		return current;
	}

	/** Sets what a build reads as its inputs now: the lists given a part at a time, and the embedded texts as their files hold them. */
	function refreshInputs():Void {
		state.inputs.settle();
		for (module in modules) {
			for (input in module.embeddedInputs)
				if (compiler.core.EmbeddedText.changed(input)) {
					// What the parse read is the input: its files as they are now, which the next parse reads.
					state.inputs.setEmbedded(module.name, [
						for (read in module.embeddedInputs)
							read.path + "=" + compiler.core.EmbeddedText.currentDigest(read.path)
					].join("\n"));
					var target = writableModule(module.name);
					if (target != null)
						target.render(new SourceFile(target.source.path, target.source.text,
							target.source.isStandardLibrarySource, target.source.physicalPath));
					break;
				}
		}
	}

	/**
	 * The modules' sources, which place the anchors the last compile's IR locations count from: for lowering that IR by itself
	 * (`HlLower.lower`, `BackendOptions.sources`).
	 */
	public function sourceAnchors():compiler.core.SourceAnchor.SourceAnchors
		return new compiler.core.SourceAnchor.SourceAnchors([for (module in state.modules)
			module.source.path => module.source]);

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

	/** Retraction snapshots currently retained by publication history (`SessionMemoryReport`). */
	public function publicationSnapshots():Array<SessionState>
		return publication.snapshots();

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

	/** Returns to a state the compiler held before, with the query database's results as that state was taken with. */
	function restore(snapshot:SessionState):Void {
		state = snapshot;
		state.undoUntaken();
		graphDirty = true;
	}

	/**
	 * Takes the state a successful build left (see `SessionState.copyForCandidate`), committing what the build wrote to the query
	 * database. The records stay ready to return to the state it replaced, and to every publication's snapshot.
	 */
	function adoptCandidate(candidate:SessionState):Void {
		var oldest = publication.oldestSnapshot();
		// A computed memo the taken build did not use, of a kind it used, is of a function its program no longer has.
		var session = candidate.sessionScope, snapshot = session.pipelineSnapshot;
		session.pendingDeclarationRollback = null;
		var commitPatch = session.pendingDeclarationCommit;
		if (commitPatch != null) {
			session.pendingDeclarationCommit = null;
			commitPatch();
		}
		if (snapshot != null)
			session.storedPipelineSnapshot.record(snapshot);
		if (oldest == null && !publication.status().tracking)
			candidate.forgetRemovedModules(state);
		// A module's unit holds its function's IR across builds that never read it (a unit a program does not reach, or whose body
		// was released): swept, the next store holds the unit without its IR, and a release has none to publish.
		var held:Null<Map<Int, Bool>> = null;
		candidate.irGeneration.retains = key -> {
			var keys = held;
			if (keys == null)
				held = keys = candidate.heldFunctionKeys();
			return keys.exists(key);
		};
		candidate.queries.sweep();
		candidate.irGeneration.retains = null;
		candidate.committed = candidate.queries.commit();
		// Only live-patching publications roll back to an earlier snapshot; plain sessions only need rollback to the adopted commit.
		var keepTo = oldest != null ? oldest.committed : publication.status().tracking
			? state.committed : candidate.committed;
		candidate.queries.keepRollbackTo(keepTo);
		state = candidate;
		graphDirty = true;
		retireSupersededSources();
	}

	/**
	 * Releases the text, bytes and anchor lookup table of every `SourceFile` the session previously held that is no longer
	 * referenced by current modules, removed modules, or retractable publication snapshots.
	 */
	@:allow(compiler.compilation)
	function retireSupersededSources():Void {
		var held = heldSourcesNow();
		for (file in heldSources.keys())
			if (!held.exists(file))
				file.releaseText(true);
		heldSources = held;
	}

	/**
	 * Releases the text of every source the session holds, once it lets this compiler go (`CompilerSession.reset`): nothing reads
	 * it again, while the process-wide table of files would keep it.
	 */
	public function retireSources():Void {
		for (file in heldSources.keys())
			file.releaseText(true);
		for (file in heldSourcesNow().keys())
			file.releaseText(true);
		heldSources = new runtime.ObjectMap();
	}

	/** Moves the texts of the sources the session holds out of the heap when a waiting server does so (`compiler.core.ColdArena`). */
	public function keepSourcesCold():Void
		for (file in heldSourcesNow().keys())
			file.keepCold();

	/** Deterministically releases any memory-mapped query store segments held by this compiler. */
	public function close():Void {
		state.queries.close();
	}

	/**
	 * The source of each module of the current state (including any `SourceFile` still referenced by live cached ASTs,
	 * semantic models, diagnostics, or canonical declarations), of the modules it removed, and of the states a rejected or
	 * retracted publication returns to.
	 */
	function heldSourcesNow():runtime.ObjectMap<SourceFile, Bool> {
		var held = new runtime.ObjectMap<SourceFile, Bool>();
		var lastHeld:Null<SourceFile> = null;
		inline function holdOrigin(file:SourceFile):Void {
			var origin = file.origin;
			if (origin != lastHeld) {
				lastHeld = origin;
				held.set(origin, true);
			}
		}
		function holdAst(program:Null<compiler.syntax.Ast.AstProgram>):Void {
			if (program == null)
				return;
			if (program.classes.length > 0) {
				holdOrigin(program.classes[0].span.file);
				return;
			}
			if (program.functions.length > 0) {
				holdOrigin(program.functions[0].span.file);
				return;
			}
			if (program.enums.length > 0) {
				holdOrigin(program.enums[0].span.file);
				return;
			}
			if (program.interfaces.length > 0) {
				holdOrigin(program.interfaces[0].span.file);
				return;
			}
			if (program.abstracts.length > 0) {
				holdOrigin(program.abstracts[0].span.file);
				return;
			}
			if (program.aliases.length > 0) {
				holdOrigin(program.aliases[0].span.file);
				return;
			}
			var dims = program.dimensions;
			if (dims != null && dims.length > 0) {
				holdOrigin(dims[0].span.file);
				return;
			}
			var fields = program.fields;
			if (fields != null && fields.length > 0) {
				holdOrigin(fields[0].span.file);
				return;
			}
			for (imp in program.imports) {
				var span = imp.span;
				if (span != null) {
					holdOrigin(span.file);
					return;
				}
			}
			var usings = program.usings;
			if (usings != null && usings.length > 0)
				holdOrigin(usings[0].span.file);
		}
		function holdCanonical(canonical:Null<compiler.semantic.CanonicalModule>):Void {
			if (canonical == null)
				return;
			if (canonical.classes.length > 0)
				holdOrigin(canonical.classes[0].span.file);
			if (canonical.functions.length > 0)
				holdOrigin(canonical.functions[0].span.file);
			if (canonical.programFunctions.length > 0)
				holdOrigin(canonical.programFunctions[0].span.file);
			if (canonical.enums.length > 0)
				holdOrigin(canonical.enums[0].span.file);
			if (canonical.interfaces.length > 0)
				holdOrigin(canonical.interfaces[0].span.file);
			if (canonical.abstracts.length > 0)
				holdOrigin(canonical.abstracts[0].span.file);
			if (canonical.aliases.length > 0)
				holdOrigin(canonical.aliases[0].span.file);
			if (canonical.dimensions.length > 0)
				holdOrigin(canonical.dimensions[0].span.file);
		}
		function holdModule(module:ModuleState):Void {
			holdOrigin(module.source);
			var ast = module.ast, lastGood = module.lastGoodAst, recovered = module.recoveredAst;
			holdAst(ast);
			if (lastGood != ast)
				holdAst(lastGood);
			if (recovered != ast && recovered != lastGood)
				holdAst(recovered);
			var model = module.semanticModel;
			if (model != null && model.program != ast && model.program != lastGood && model.program != recovered)
				holdAst(model.program);
			var lastGoodModel = module.lastGoodSemanticModel;
			if (lastGoodModel != null && lastGoodModel.program != ast && lastGoodModel.program != lastGood
				&& lastGoodModel.program != recovered)
				holdAst(lastGoodModel.program);
			var recoveredModel = module.recoveredSemanticModel;
			if (recoveredModel != null && recoveredModel.program != ast && recoveredModel.program != lastGood
				&& recoveredModel.program != recovered)
				holdAst(recoveredModel.program);
			for (d in module.diagnostics)
				holdOrigin(d.span.file);
		}
		function hold(modules:Map<String, ModuleState>):Void
			for (module in modules)
				holdModule(module);
		hold(state.modules);
		for (name in state.modules.keys())
			holdCanonical(state.canonicalOf(name));
		hold(state.removedModules);
		for (snapshot in publication.snapshots()) {
			hold(snapshot.modules);
			hold(snapshot.removedModules);
		}
		return held;
	}

	function get_modules():Map<String, ModuleState>
		return state.modules;

	function get_semanticWorkspace():SemanticWorkspace
		return state.semanticWorkspace;

	function get_types():TypeRegistry
		return state.types;

	function get_lastTypedProgram():Null<TypedProgram>
		return state.lastTypedProgram;

	function get_sessionScope():compiler.compilation.SessionScope
		return state.sessionScope;

	function get_pipelineSnapshot():Null<compiler.compilation.PipelineSnapshot>
		return state.sessionScope.pipelineSnapshot;

	function get_backend():BackendSession
		return state.backend;

	function identitySalt():String {
		var version = defines.get("compiler-version");
		if (version == null)
			version = compiler.modules.CodeIdentityTable.compilerVersion();
		var lines = [
			for (name => value in defines)
				if (name != "compiler-version") name + "=" + value
		];
		std.Comparison.sort(lines);
		return "compiler:" + version + "\n" + lines.join("\n");
	}

	/** Select the C ABI used by native-layout queries and source records. */
	public function nativeLayoutTarget():String {
		var configured = defines.get("native-abi-target");
		if (configured != null)
			return configured;
		var interfaceTarget:Null<String> = null;
		for (model in ffi.interfaces()) {
			if (interfaceTarget == null)
				interfaceTarget = model.target;
			else if (interfaceTarget != model.target)
				throw new InternalError('Native layout queries require one HXI target, found "$interfaceTarget" and "${model.target}"');
		}
		if (interfaceTarget != null)
			return interfaceTarget;
		// A `target` define that names no backend names the C ABI itself.
		var named = defines.get("target");
		return isWasmTarget() || named == null || BackendTargets.parse(named) != null ? portableProfile() : named;
	}

	/** The portable C ABI profile the backend builds for, which portable FFI interfaces are laid out for. */
	function portableProfile():String
		return backendTarget == Wasm32 || backendTarget == WasmGc ? "portable-abi32" : "portable-abi64";

	/** True when the active target uses one of the experimental WebAssembly backends. */
	public function isWasmTarget():Bool
		return BackendTargets.isWasm(backendTarget);

	public function moduleIdBytes():Bytes
		return moduleId;

	public function publicationPersistence():{final tracking:Bool;
	final revision:Int;
	final abi:Null<BackendAbiBaseline>;
	} return publication.persistence();
}

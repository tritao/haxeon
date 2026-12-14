package compiler.compilation;

import compiler.ir.passes.IrInliner.IrInlineCache;
import compiler.query.ComputedQueryKind;
import compiler.types.typing.RetainedFromPrevious.OwnerSpecialization;

/** Cached `reflectable:...` input segment for `FrontendIrAssemblyPhase.pipelineInputs`. */
typedef PipelineReflectableCache = {
	final objects:Array<compiler.ir.Ir.IrObject>;
	final reflectable:Array<String>;
	final part:String;
}

/** Cached static environment segments for `FrontendIrAssemblyPhase.pipelineInputs`. */
typedef PipelineStaticEnvCache = {
	final defines:Map<String, String>;
	final valueTarget:compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
	final wasm:Bool;
	final live:Bool;
	final development:Bool;
	final options:compiler.CompileOptions;
	final instrument:String;
	final exported:Array<String>;
	final profile:compiler.ir.pipeline.TargetProfile;
	final prefix:String;
	final profileLine:String;
}

/** Cached derived string pieces of `FrontendIrAssemblyPhase.pipelineInputs`. */
typedef PipelineInputsCache = {
	final reflectable:Null<PipelineReflectableCache>;
	final staticEnv:Null<PipelineStaticEnvCache>;
}

/** The modules an entry reached in its last build, with what each depended on then (`SessionScope.reachability`). */
typedef ReachabilityCache = {
	final names:Array<String>;
	final dependencies:Map<String, Array<String>>;
	final initializationClasses:Array<String>;

	/** Each module's part of `initializationClasses`: the classes it declares, in order. */
	final classes:Map<String, Array<String>>;
}

/**
 * The function indices of the last HashLink build, by name, as linked (`HashLinkBackendSession`), with the sections they were linked
 * as: a write from those sections that links the same gives these indices again, the same object.
 */
typedef HlLinkedIndices = {
	final indices:Map<String, Int>;
	final sections:compiler.backend.hl.HlSectionWriter.HlSectionCache;
}

/**
 * What a session keeps for its next build and nothing else reads: the memos a warm build reuses instead of working again, and
 * the products a restarted session takes from a query store. The build scope is the rest of `SessionState` and the build's own
 * `FrontendBuild`, which every build reads, and `BuildRetentionPolicy` lets it go as early as a build that keeps no session allows.
 *
 * Each module's part is with the module (`ModuleState.sessionRecord`, written through `moduleRecord`), so that it is copied and
 * rolled back as the module is.
 *
 * A build reaches this only through `CompilationContext.session`, which is null when the compile keeps no session
 * (`CompileOptions.keepSession` off): such a build never writes a memo here, so it has nothing here to release, and a memo added
 * here is a session's alone without a release of its own. The query kinds are registered with the database when the state is
 * made, before a store loads, so they exist (empty) on every state; the plain values start empty.
 *
 * A state's copy (`SessionState.copyForCandidate`) shares the query kinds, whose records the database rolls back with the
 * state, and takes the plain values as they are; a build that is not taken leaves the state's own as they were.
 */
@:nullSafety(Strict)
class SessionScope {
	/** What the IR stages made of each function (`IrStageMemos`), mostly in the session's database. */
	public final stageMemos:compiler.ir.reuse.IrStageMemos;

	/** What the HashLink backend's steps over the final IR work out from each function (`HlFunctionQueries`). */
	public final hlFunctions:compiler.backend.hl.incremental.HlFunctionQueries;

	/**
	 * The objects a build published, as a whole (`FrontendIrAssemblyPhase.ObjectPublication`), which the next build takes while what
	 * they were made of holds.
	 */
	public final objectPublication:FrontendIrAssemblyPhase.ObjectPublication;

	/**
	 * The generic owner specializations the last builds typed, with what typing each produced (`OwnerSpecialization`), by the
	 * specialization's symbol: put every build by the typer, the kept one while nothing it read changed (`RetainedFromPrevious`).
	 */
	public final ownerSpecializations:ComputedQueryKind<OwnerSpecialization>;

	/** The last plain build's `PipelineSnapshot`, persisted in the query store so an unchanged restart skips the IR stages. */
	public final storedPipelineSnapshot:StoredPipelineSnapshot;

	/** Persisted per-function lowered C units (`hlc-units`), loaded lazily only when the C backend runs. */
	public final storedHlcUnits:compiler.query.StoredBackendUnits;

	/** Persisted build-level HLC manifest (`hlc-manifest`), loaded lazily only when the C backend runs. */
	public final storedHlcManifest:compiler.backend.c.StoredHlcManifest;

	/** Persisted per-function encoded Wasm bodies (`wasm-units`), loaded lazily only when the Wasm backend runs. */
	public final storedWasmUnits:compiler.query.StoredBackendUnits;

	/** Persisted build-level Wasm manifest (`wasm-manifest`), loaded lazily only when the Wasm backend runs. */
	public final storedWasmManifest:compiler.backend.wasm.incremental.StoredWasmManifest;

	/**
	 * The purity nodes the session's last builds walked, by module (`StoredPurity`): `ProgramPurity.update` starts from them and gives
	 * them what changed. A compile without a session infers purity once.
	 */
	public final storedPurity:compiler.semantic.StoredPurity;

	/**
	 * What the prune and retention read of each function's IR (`ModuleFunctionEdges.UnitIrFacts`), kept with the store: a next
	 * build reads them rather than the bodies. A compile without a session makes them afresh where it reads them.
	 */
	public final unitIrFacts:compiler.ir.reuse.IrFunctionValues<ModuleFunctionEdges.UnitIrFacts>;

	/**
	 * What the last successful plain build made its final IR and module from (see `PipelineSnapshot`). A build whose inputs are equal
	 * reuses both.
	 */
	public var pipelineSnapshot:Null<PipelineSnapshot> = null;

	/** The inliner's output as the last build published it (`IrInlineCache`). */
	public var inlineCache:IrInlineCache = new IrInlineCache();

	/** Cached derived string segments for `FrontendIrAssemblyPhase.pipelineInputs`. */
	public var pipelineInputsCache:Null<PipelineInputsCache> = null;

	/**
	 * What each declaration's types gave the program's registries in the last build that typed (`ProgramTypeUses`), by the
	 * declaration's name: the next build keeps the uses of a declaration that is the object they were made of. Replaced by each
	 * such build, so a build that is not taken leaves the one before it.
	 */
	public var programTypeUses:Map<String, compiler.types.typing.ProgramTypeUses> = [];

	/** Cached non-empty registration indices for `TypedProgramAssembler` / `ProgramTyper` across pure body edits. */
	public var registrationSummary:Null<compiler.types.typing.TypedProgramAssembler.KeptRegistrationSummary> = null;

	/** Cached `@:parallel` closure scan results per immutable `TypedFunction` identity. */
	public var parallelSafetyCache:Null<compiler.types.analysis.ParallelSafetyChecker.ParallelSafetyCache> = null;

	/**
	 * Per-module helper and retention summaries of the last typed program, which typing a warm edit refreshes for the modules that
	 * changed (`FrontendTypingPhase.retainedFromPreviousCached`).
	 */
	public var retentionCache:Null<FrontendTypingPhase.RetentionCache> = null;

	/** The modules each entry and its roots reached in the last build that walked them (`FrontendGraphPhase`), by that key. */
	public var reachability:Map<String, ReachabilityCache> = [];

	/** The function indices of the last HashLink build (`HlLinkedIndices`), or null before one. */
	public var hlLinkedIndices:Null<HlLinkedIndices> = null;

	/**
	 * The last committed non-lazy build's assembled declarations, owners and derived methods (`SemanticAssembly`): reused on
	 * warm body-only edits by patching only the rebuilt module(s) instead of sweeping all modules.
	 */
	public var assemblySnapshot:Null<compiler.semantic.SemanticAssembly.AssemblySnapshot> = null;

	/** The program's units as the last build's prune found them (`ProgramUnits`), which the next build extends; null before one. */
	public var programUnits:Null<ProgramUnits.ProgramUnitsMark> = null;

	/** The session's query kinds, made by `SessionState`'s constructor in the order the database numbers its kinds. */
	public function new(stageMemos:compiler.ir.reuse.IrStageMemos,
			hlFunctions:compiler.backend.hl.incremental.HlFunctionQueries,
			objectPublication:FrontendIrAssemblyPhase.ObjectPublication,
			ownerSpecializations:ComputedQueryKind<OwnerSpecialization>, storedPipelineSnapshot:StoredPipelineSnapshot,
			storedHlcUnits:compiler.query.StoredBackendUnits, storedHlcManifest:compiler.backend.c.StoredHlcManifest,
			storedWasmUnits:compiler.query.StoredBackendUnits,
			storedWasmManifest:compiler.backend.wasm.incremental.StoredWasmManifest,
			storedPurity:compiler.semantic.StoredPurity,
			unitIrFacts:compiler.ir.reuse.IrFunctionValues<ModuleFunctionEdges.UnitIrFacts>) {
		this.stageMemos = stageMemos;
		this.hlFunctions = hlFunctions;
		this.objectPublication = objectPublication;
		this.ownerSpecializations = ownerSpecializations;
		this.storedPipelineSnapshot = storedPipelineSnapshot;
		this.storedHlcUnits = storedHlcUnits;
		this.storedHlcManifest = storedHlcManifest;
		this.storedWasmUnits = storedWasmUnits;
		this.storedWasmManifest = storedWasmManifest;
		this.storedPurity = storedPurity;
		this.unitIrFacts = unitIrFacts;
	}

	/** The scope of a state's copy: the same query kinds, and the plain values as they are now (see the class comment). */
	public function forCandidate():SessionScope {
		var result = new SessionScope(stageMemos, hlFunctions, objectPublication, ownerSpecializations,
			storedPipelineSnapshot, storedHlcUnits, storedHlcManifest, storedWasmUnits, storedWasmManifest,
			storedPurity,
			unitIrFacts);
		result.pipelineSnapshot = pipelineSnapshot;
		result.inlineCache = inlineCache.copy();
		result.pipelineInputsCache = pipelineInputsCache;
		result.programTypeUses = programTypeUses;
		result.registrationSummary = registrationSummary;
		result.parallelSafetyCache = parallelSafetyCache;
		result.retentionCache = retentionCache;
		result.reachability = reachability.copy();
		result.hlLinkedIndices = hlLinkedIndices;
		result.assemblySnapshot = assemblySnapshot;
		result.programUnits = programUnits;
		return result;
	}

	/**
	 * The session's record of `state` (`ModuleSessionRecord`), made when first asked for. `state` is the build's own copy of the
	 * module (`SessionState.writableState`), as the record is written in place.
	 */
	public function moduleRecord(state:compiler.modules.ModuleState):compiler.modules.ModuleSessionRecord
		return state.writableSessionRecord();

	/** Records the modules `key` reached (`ReachabilityCache`), with the dependencies each of `modules` has now. */
	public function cacheReachability(key:String, modules:Map<String, compiler.modules.ModuleState>,
			names:Array<String>,
			initializationClasses:Array<String>, classes:Map<String, Array<String>>):Void {
		var dependencies:Map<String, Array<String>> = [];
		for (name in names) {
			var state = modules.get(name);
			// A module's dependencies are replaced whole when it is analyzed again, never changed in place.
			if (state != null)
				dependencies.set(name, state.dependencies);
		}
		reachability.set(key, {
			names: names.copy(),
			dependencies: dependencies,
			initializationClasses: initializationClasses.copy(),
			classes: classes
		});
	}
}

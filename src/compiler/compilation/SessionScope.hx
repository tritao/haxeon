package compiler.compilation;

import compiler.ir.passes.inlining.IrInliner.IrInlineCache;
import compiler.query.ComputedQueryKind;
import compiler.types.typing.RetainedFromPrevious.OwnerSpecialization;

/** Cached `reflectable:...` input segment for `FrontendIrAssemblyPhase.pipelineInputs`. */
typedef PipelineReflectableCache = {
	final objects:Array<compiler.ir.model.Ir.IrObject>;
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

/**
 * What a session keeps for its next build and nothing else reads: the memos a warm build reuses instead of working again, and
 * the products a restarted session takes from a query store. The build scope is the rest of `SessionState` and the build's own
 * `FrontendBuild`, which every build reads, and `BuildRetentionPolicy` lets it go as early as a build that keeps no session allows.
 *
 * A build reaches this only through `CompilationContext.session`, which is null when the compile keeps no session
 * (`CompileOptions.keepSession` off): such a build never writes a memo here, so it has nothing here to release, and a memo added
 * here is a session's alone without a release of its own. The query kinds are registered with the database when the state is
 * made, before a store loads, so they exist (empty) on every state; the plain values start empty.
 *
 * A state's copy (`SessionState.copyForCandidate`) shares the query kinds, whose records the database rolls back with the
 * state, and takes the plain values as they are; a build that is not taken leaves the state's own as they were.
 */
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

	/** The session's query kinds, made by `SessionState`'s constructor in the order the database numbers its kinds. */
	public function new(stageMemos:compiler.ir.reuse.IrStageMemos,
			hlFunctions:compiler.backend.hl.incremental.HlFunctionQueries,
			objectPublication:FrontendIrAssemblyPhase.ObjectPublication,
			ownerSpecializations:ComputedQueryKind<OwnerSpecialization>, storedPipelineSnapshot:StoredPipelineSnapshot,
			storedHlcUnits:compiler.query.StoredBackendUnits, storedHlcManifest:compiler.backend.c.StoredHlcManifest,
			storedWasmUnits:compiler.query.StoredBackendUnits,
			storedWasmManifest:compiler.backend.wasm.incremental.StoredWasmManifest) {
		this.stageMemos = stageMemos;
		this.hlFunctions = hlFunctions;
		this.objectPublication = objectPublication;
		this.ownerSpecializations = ownerSpecializations;
		this.storedPipelineSnapshot = storedPipelineSnapshot;
		this.storedHlcUnits = storedHlcUnits;
		this.storedHlcManifest = storedHlcManifest;
		this.storedWasmUnits = storedWasmUnits;
		this.storedWasmManifest = storedWasmManifest;
	}

	/** The scope of a state's copy: the same query kinds, and the plain values as they are now (see the class comment). */
	public function forCandidate():SessionScope {
		var result = new SessionScope(stageMemos, hlFunctions, objectPublication, ownerSpecializations,
			storedPipelineSnapshot, storedHlcUnits, storedHlcManifest, storedWasmUnits, storedWasmManifest);
		result.pipelineSnapshot = pipelineSnapshot;
		result.inlineCache = inlineCache.copy();
		result.pipelineInputsCache = pipelineInputsCache;
		result.programTypeUses = programTypeUses;
		result.registrationSummary = registrationSummary;
		result.parallelSafetyCache = parallelSafetyCache;
		result.retentionCache = retentionCache;
		return result;
	}
}

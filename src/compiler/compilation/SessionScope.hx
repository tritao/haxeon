package compiler.compilation;

import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.query.WrittenQueryKind;
import compiler.semantic.DeclarationFacts.UnitCheck;
import compiler.semantic.SemanticAssembly.AssemblySnapshot;
import compiler.types.analysis.ParallelSafetyChecker.ParallelSafetyCache;
import compiler.types.typing.ProgramTypeUses;
import compiler.types.typing.RetainedFromPrevious.OwnerSpecialization;
import compiler.types.typing.TypedProgramAssembler.KeptRegistrationSummary;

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
 * made, before a store loads, so they exist (empty) on every state.
 *
 * All of it is in the session's database, so every copy of a state shares the one scope (`SessionState.copyForCandidate`). What a
 * build leaves for the next one as a whole (the pipeline snapshot, the type uses, the reachability, ...) is a written value
 * (`WrittenQueryKind`), set in the transaction of the build in progress: the database keeps it when the build is taken and undoes it
 * when the session returns to a state before it (`QueryDatabase.rollBack`), so a build that fails or is dropped leaves the last
 * taken build's values without a copy of them per state. A value is replaced whole, never changed in place, except the caches that
 * check what they hold against the objects they were made from (`retentionCache`, `parallelSafetyCache`) and the program purity
 * (`purities`), which every build reads, with a session or without, and the build that brings it up to date changes in place
 * (`WrittenQueryKind.changeInPlace`). The IR stages' warm caches are written values too, registered here after the rest
 * (`IrStageMemos.registerWarmCaches`).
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
	 * reuses both. A written value (`pipelineSnapshots`, see the class comment).
	 */
	public var pipelineSnapshot(get, set):Null<PipelineSnapshot>;

	/** Cached derived string segments for `FrontendIrAssemblyPhase.pipelineInputs`. A written value (`pipelineInputs`). */
	public var pipelineInputsCache(get, set):Null<PipelineInputsCache>;

	/**
	 * What each declaration's types gave the program's registries in the last build that typed (`ProgramTypeUses`), by the
	 * declaration's name: the next build keeps the uses of a declaration that is the object they were made of. Replaced by each
	 * such build; null before one. A written value (`typeUses`).
	 */
	public var programTypeUses(get, set):Null<Map<String, ProgramTypeUses>>;

	/**
	 * Cached non-empty registration indices for `TypedProgramAssembler` / `ProgramTyper` across pure body edits. A written value
	 * (`registrations`).
	 */
	public var registrationSummary(get, set):Null<KeptRegistrationSummary>;

	/**
	 * Cached `@:parallel` closure scan results per immutable `TypedFunction` identity, made by the first build that checks. A written
	 * value (`parallelSafety`), filled in place: what it holds is checked against the function it was made from.
	 */
	public var parallelSafetyCache(get, set):Null<ParallelSafetyCache>;

	/**
	 * Per-module helper and retention summaries of the last typed program, which typing a warm edit refreshes for the modules that
	 * changed (`FrontendTypingPhase.retainedFromPreviousCached`). A written value (`retention`), refreshed in place: what it holds
	 * is checked against the module states it was made from.
	 */
	public var retentionCache(get, set):Null<FrontendTypingPhase.RetentionCache>;

	/**
	 * The modules each entry and its roots reached in the last build that walked them (`FrontendGraphPhase`), by that key; null
	 * before one. A written value (`reachabilities`), copied when a walk changes it (`cacheReachability`).
	 */
	public var reachability(get, never):Null<Map<String, ReachabilityCache>>;

	/** The function indices of the last HashLink build (`HlLinkedIndices`), or null before one. A written value (`linkedIndices`). */
	public var hlLinkedIndices(get, set):Null<HlLinkedIndices>;

	/**
	 * The last committed non-lazy build's assembled declarations, owners and derived methods (`SemanticAssembly`): reused on
	 * warm body-only edits by patching only the rebuilt module(s) instead of sweeping all modules. A written value
	 * (`assemblySnapshots`).
	 */
	public var assemblySnapshot(get, set):Null<AssemblySnapshot>;

	/**
	 * The program's units as the last build's prune found them (`ProgramUnits`), which the next build extends; null before one. A
	 * written value (`units`).
	 */
	public var programUnits(get, set):Null<ProgramUnits.ProgramUnitsMark>;

	/**
	 * Where the last check of the units against what they read stood (`DeclarationFacts.UnitCheck`), which the next build's check
	 * starts from; null before one, and in a compile without a session, whose check takes every unit. A written value (`unitChecks`),
	 * so it is undone with the units' records it vouches for.
	 */
	public var unitCheck(get, set):Null<UnitCheck>;

	// The written values above, each at key 0.
	public final pipelineSnapshots:WrittenQueryKind<PipelineSnapshot>;
	public final reachabilities:WrittenQueryKind<Map<String, ReachabilityCache>>;

	final pipelineInputs:WrittenQueryKind<PipelineInputsCache>;
	final typeUses:WrittenQueryKind<Map<String, ProgramTypeUses>>;
	final registrations:WrittenQueryKind<KeptRegistrationSummary>;
	final parallelSafety:WrittenQueryKind<ParallelSafetyCache>;
	final retention:WrittenQueryKind<FrontendTypingPhase.RetentionCache>;
	final linkedIndices:WrittenQueryKind<HlLinkedIndices>;
	final assemblySnapshots:WrittenQueryKind<AssemblySnapshot>;
	final units:WrittenQueryKind<ProgramUnits.ProgramUnitsMark>;
	final unitChecks:WrittenQueryKind<UnitCheck>;

	/**
	 * The program purity every copy of the state shares (`SessionState.purity`), at key 0: changed in place by the build that brings
	 * it up to date (`SessionState.updatingPurity`), so a build not taken leaves none, and the next build infers it anew from
	 * `storedPurity`.
	 */
	public final purities:WrittenQueryKind<compiler.semantic.ProgramPurity>;

	/**
	 * The last change of a lowering fact the builds scanned their units for (`SessionState.loweringChangesSeen`), at key 0: a state
	 * the session returns to has not seen the changes of a build it abandoned, whose IR its units do not hold.
	 */
	public final loweringChanges:WrittenQueryKind<Int>;

	/**
	 * The session's query kinds, made by `SessionState`'s constructor in the order the database numbers its kinds; the written
	 * values' kinds are registered here, after them.
	 */
	public function new(queries:QueryDatabase, stageMemos:compiler.ir.reuse.IrStageMemos,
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
		pipelineSnapshots = queries.register(new WrittenQueryKind<PipelineSnapshot>("session-pipeline-snapshot"));
		pipelineInputs = queries.register(new WrittenQueryKind<PipelineInputsCache>("session-pipeline-inputs"));
		typeUses = queries.register(new WrittenQueryKind<Map<String, ProgramTypeUses>>("session-type-uses"));
		registrations = queries.register(new WrittenQueryKind<KeptRegistrationSummary>("session-registration"));
		parallelSafety = queries.register(new WrittenQueryKind<ParallelSafetyCache>("session-parallel-safety"));
		retention = queries.register(new WrittenQueryKind<FrontendTypingPhase.RetentionCache>("session-retention"));
		reachabilities = queries.register(new WrittenQueryKind<Map<String, ReachabilityCache>>("session-reachability"));
		linkedIndices = queries.register(new WrittenQueryKind<HlLinkedIndices>("session-hl-linked-indices"));
		assemblySnapshots = queries.register(new WrittenQueryKind<AssemblySnapshot>("session-assembly-snapshot"));
		units = queries.register(new WrittenQueryKind<ProgramUnits.ProgramUnitsMark>("session-program-units"));
		unitChecks = queries.register(new WrittenQueryKind<UnitCheck>("session-unit-check"));
		purities = queries.register(new WrittenQueryKind<compiler.semantic.ProgramPurity>("session-purity"));
		loweringChanges = queries.register(new WrittenQueryKind<Int>("session-lowering-changes-seen"));
		stageMemos.registerWarmCaches();
		hlFunctions.registerWarmCaches();
	}

	inline function get_pipelineSnapshot():Null<PipelineSnapshot>
		return pipelineSnapshots.value(0);

	inline function set_pipelineSnapshot(value:Null<PipelineSnapshot>):Null<PipelineSnapshot> {
		pipelineSnapshots.write(0, value);
		return value;
	}

	inline function get_pipelineInputsCache():Null<PipelineInputsCache>
		return pipelineInputs.value(0);

	inline function set_pipelineInputsCache(value:Null<PipelineInputsCache>):Null<PipelineInputsCache> {
		pipelineInputs.write(0, value);
		return value;
	}

	inline function get_programTypeUses():Null<Map<String, ProgramTypeUses>>
		return typeUses.value(0);

	inline function set_programTypeUses(value:Null<Map<String, ProgramTypeUses>>):Null<Map<String, ProgramTypeUses>> {
		typeUses.write(0, value);
		return value;
	}

	inline function get_registrationSummary():Null<KeptRegistrationSummary>
		return registrations.value(0);

	inline function set_registrationSummary(value:Null<KeptRegistrationSummary>):Null<KeptRegistrationSummary> {
		registrations.write(0, value);
		return value;
	}

	inline function get_parallelSafetyCache():Null<ParallelSafetyCache>
		return parallelSafety.value(0);

	inline function set_parallelSafetyCache(value:Null<ParallelSafetyCache>):Null<ParallelSafetyCache> {
		parallelSafety.write(0, value);
		return value;
	}

	inline function get_retentionCache():Null<FrontendTypingPhase.RetentionCache>
		return retention.value(0);

	inline function set_retentionCache(value:Null<FrontendTypingPhase.RetentionCache>):Null<FrontendTypingPhase.RetentionCache> {
		retention.write(0, value);
		return value;
	}

	inline function get_reachability():Null<Map<String, ReachabilityCache>>
		return reachabilities.value(0);

	inline function get_hlLinkedIndices():Null<HlLinkedIndices>
		return linkedIndices.value(0);

	inline function set_hlLinkedIndices(value:Null<HlLinkedIndices>):Null<HlLinkedIndices> {
		linkedIndices.write(0, value);
		return value;
	}

	inline function get_assemblySnapshot():Null<AssemblySnapshot>
		return assemblySnapshots.value(0);

	inline function set_assemblySnapshot(value:Null<AssemblySnapshot>):Null<AssemblySnapshot> {
		assemblySnapshots.write(0, value);
		return value;
	}

	inline function get_programUnits():Null<ProgramUnits.ProgramUnitsMark>
		return units.value(0);

	inline function set_programUnits(value:Null<ProgramUnits.ProgramUnitsMark>):Null<ProgramUnits.ProgramUnitsMark> {
		units.write(0, value);
		return value;
	}

	inline function get_unitCheck():Null<UnitCheck>
		return unitChecks.value(0);

	inline function set_unitCheck(value:Null<UnitCheck>):Null<UnitCheck> {
		unitChecks.write(0, value);
		return value;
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
		// A new map: the one written is the state's the build started from, which a build that is not taken leaves as it was.
		var last = reachability, next:Map<String, ReachabilityCache> = last == null ? [] : last.copy();
		next.set(key, {
			names: names.copy(),
			dependencies: dependencies,
			initializationClasses: initializationClasses.copy(),
			classes: classes
		});
		reachabilities.write(0, next);
	}
}

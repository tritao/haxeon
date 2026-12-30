package compiler.compilation;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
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

/** Per-module graph dependencies and declared classes tracked by `SessionScope.moduleGraphFacts`. */
typedef ModuleGraphFacts = {
	final present:Bool;
	final dependencies:Array<String>;
	final classes:Array<String>;
}

/** The modules an entry reached in its last build, with their class initialization order (`SessionScope.reachabilities`). */
typedef ReachabilityCache = {
	final names:Array<String>;
	final initializationClasses:Array<String>;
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
 * check what they hold against the objects they were made from (`retentionCache`, `parallelSafetyCache`). The IR stages' warm caches
 * are written values too, registered here after the rest (`IrStageMemos.registerWarmCaches`).
 */
class SessionScope {
	/** What the IR stages made of each function (`IrStageMemos`), mostly in the session's database. */
	public final stageMemos:compiler.ir.reuse.IrStageMemos;

	/**
	 * Whether a build has started since the session's syntax bodies were last held packed (`SessionState.packBodies`): it
	 * makes bodies, and unpacks those it reads. The session's, as the bodies are, whichever state a build runs on.
	 */
	public var bodiesToPack = false;

	/**
	 * Whether the session's host packs what a build kept once its requester has the answer (`CompilerSession.betweenBuilds`), as it
	 * did after an earlier build. A later build of one that does not packs what it lowered itself; a session's first build leaves
	 * it to `SessionState.packBodies`, after its answer or before the next build.
	 */
	public var packedBetweenBuilds = false;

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
	 * What the prune and retention read of each function's IR (`ModuleFunctionEdges.UnitIrFacts`), kept with the store: a next
	 * build reads them rather than the bodies. A compile without a session makes them afresh where it reads them.
	 */
	public final unitIrFacts:compiler.ir.reuse.IrFunctionValues<ModuleFunctionEdges.UnitIrFacts>;

	/** Pre-pipeline `IrEdges` per generated function for `IrDemandWalk`, kept separate from `IrStageMemos.edgeLists` so pipeline rewrites never evict them. */
	public final demandEdges:compiler.ir.reuse.IrFunctionValues<compiler.ir.analysis.IrEdges>;

	/**
	 * What the last successful plain build made its final IR and module from (see `PipelineSnapshot`). A build whose inputs are equal
	 * reuses both. A written value (`pipelineSnapshots`, see the class comment).
	 */
	public var pipelineSnapshot(get, set):Null<PipelineSnapshot>;

	/** Cached derived string segments for `FrontendIrAssemblyPhase.pipelineInputs`. A written value (`pipelineInputs`). */
	public var pipelineInputsCache(get, set):Null<PipelineInputsCache>;

	/**
	 * What each declaration's types gave the program's registries in the last build that typed (`ProgramTypeUses`), keyed by
	 * interned declaration name (`SymbolTable`): kept while the declaration is the object it was made from, dropped on rollback
	 * (`ofState = true`).
	 */
	public final typeUses:ComputedQueryKind<ProgramTypeUses>;

	/**
	 * Dependency-tracked per-function `@:parallel` closure scan cache (`ParallelSafetyCache`), backed by `ComputedQueryKind`s in
	 * the session's database.
	 */
	public final parallelSafety:ParallelSafetyCache;

	/**
	 * Per-module graph dependencies and declared classes (`ModuleGraphFacts`), keyed by module id (`BuildInputs.moduleId`):
	 * read by `reachabilities` so a body-only edit hits early cutoff and a dependency/class edit invalidates only affected
	 * reachability entries.
	 */
	public final moduleGraphFacts:ComputedQueryKind<ModuleGraphFacts>;

	/**
	 * The modules each entry and its roots reached in the last build that walked them (`FrontendGraphPhase`), keyed by interned
	 * reachability key (`SymbolTable`) and recording reads on `moduleGraphFacts`.
	 */
	public final reachabilities:ComputedQueryKind<ReachabilityCache>;

	/**
	 * Cached non-empty registration indices for `TypedProgramAssembler` / `ProgramTyper` across pure body edits. A written value
	 * (`registrations`).
	 */
	public var registrationSummary(get, set):Null<KeptRegistrationSummary>;

	/**
	 * Per-module helper and retention summaries of the last typed program, which typing a warm edit refreshes for the modules that
	 * changed (`FrontendTypingPhase.retainedFromPreviousCached`). A written value (`retention`), refreshed in place: what it holds
	 * is checked against the module states it was made from.
	 */
	public var retentionCache(get, set):Null<FrontendTypingPhase.RetentionCache>;

	/**
	 * Per-module opened-structures summary of the last build, refreshed incrementally for changed modules
	 * (`FrontendTypingPhase.collectAllOpenedStructures`). A written value (`openedStructures`).
	 */
	public var openedStructuresCache(get, set):Null<FrontendTypingPhase.OpenedStructuresCache>;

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
	 * What gave each edge first in the last demand walk that reached everything the program does (`DemandedBodies`), while later builds
	 * only extended what it reaches; null when none holds. A written value (`demandGivers`).
	 */
	public var demandWalkGivers(get, set):Null<compiler.semantic.EdgeGivers>;

	/**
	 * Snapshot of the last on-demand IR generation walk (`IrDemandWalk.DemandIrSnapshot`), reused in O(changed) on warm body
	 * edits whose new edges stay within `followed`. A written value (`demandIrSnapshots`).
	 */
	public var demandIrSnapshot(get, set):Null<compiler.ir.gen.IrDemandWalk.DemandIrSnapshot>;

	/**
	 * Live-build per-function scanned runtime surface needs (`IrRuntimeNeeds.scanTyped`), keyed by `functionKey()`, kept so a
	 * function whose typed body was released after being reached still contributes identical runtime needs if later unreached.
	 */
	public final liveRuntimeNeeds:Map<Int, {flags:Int, fastPaths:Null<Array<String>>}> = [];

	/**
	 * Where the last check of the units against what they read stood (`DeclarationFacts.UnitCheck`), which the next build's check
	 * starts from; null before one, and in a compile without a session, whose check takes every unit. A written value (`unitChecks`),
	 * so it is undone with the units' records it vouches for.
	 */
	public var unitCheck(get, set):Null<UnitCheck>;

	@:processWide("immutable empty module graph facts for removed modules")
	public static final ABSENT_GRAPH_FACTS:ModuleGraphFacts = {
		present: false,
		dependencies: [],
		classes: []
	};

	/** Rollback hook for an in-place `DeclarationIndex.patchClasses` on an untaken candidate build. */
	public var pendingDeclarationRollback:Null<() -> Void> = null;

	/** Commit hook for an in-place `DeclarationIndex.patchClasses` once a candidate build is adopted. */
	public var pendingDeclarationCommit:Null<() -> Void> = null;

	// The written values above, each at key 0.
	public final pipelineSnapshots:WrittenQueryKind<PipelineSnapshot>;

	final pipelineInputs:WrittenQueryKind<PipelineInputsCache>;
	final registrations:WrittenQueryKind<KeptRegistrationSummary>;
	final retention:WrittenQueryKind<FrontendTypingPhase.RetentionCache>;
	final openedStructures:WrittenQueryKind<FrontendTypingPhase.OpenedStructuresCache>;
	final linkedIndices:WrittenQueryKind<HlLinkedIndices>;
	final assemblySnapshots:WrittenQueryKind<AssemblySnapshot>;
	final units:WrittenQueryKind<ProgramUnits.ProgramUnitsMark>;
	final demandGivers:WrittenQueryKind<compiler.semantic.EdgeGivers>;
	final demandIrSnapshots:WrittenQueryKind<compiler.ir.gen.IrDemandWalk.DemandIrSnapshot>;
	final unitChecks:WrittenQueryKind<UnitCheck>;

	/**
	 * The last change of a lowering fact the builds scanned their units for (`SessionState.loweringChangesSeen`), at key 0: a state
	 * the session returns to has not seen the changes of a build it abandoned, whose IR its units do not hold.
	 */
	public final loweringChanges:WrittenQueryKind<Int>;

	/**
	 * The session's query kinds, made by `SessionState`'s constructor in the order the database numbers its kinds; the written
	 * values' kinds are registered here, after them.
	 */
	public function new(queries:QueryDatabase, inputs:BuildInputs, stageMemos:compiler.ir.reuse.IrStageMemos,
			hlFunctions:compiler.backend.hl.incremental.HlFunctionQueries,
			objectPublication:FrontendIrAssemblyPhase.ObjectPublication,
			ownerSpecializations:ComputedQueryKind<OwnerSpecialization>, storedPipelineSnapshot:StoredPipelineSnapshot,
			storedHlcUnits:compiler.query.StoredBackendUnits, storedHlcManifest:compiler.backend.c.StoredHlcManifest,
			storedWasmUnits:compiler.query.StoredBackendUnits,
			storedWasmManifest:compiler.backend.wasm.incremental.StoredWasmManifest,
			unitIrFacts:compiler.ir.reuse.IrFunctionValues<ModuleFunctionEdges.UnitIrFacts>,
			demandEdges:compiler.ir.reuse.IrFunctionValues<compiler.ir.analysis.IrEdges>) {
		this.stageMemos = stageMemos;
		this.hlFunctions = hlFunctions;
		this.objectPublication = objectPublication;
		this.ownerSpecializations = ownerSpecializations;
		this.storedPipelineSnapshot = storedPipelineSnapshot;
		this.storedHlcUnits = storedHlcUnits;
		this.storedHlcManifest = storedHlcManifest;
		this.storedWasmUnits = storedWasmUnits;
		this.storedWasmManifest = storedWasmManifest;
		this.unitIrFacts = unitIrFacts;
		this.demandEdges = demandEdges;
		pipelineSnapshots = queries.register(new WrittenQueryKind<PipelineSnapshot>("session-pipeline-snapshot", false,
			true), Output);
		pipelineInputs = queries.register(new WrittenQueryKind<PipelineInputsCache>("session-pipeline-inputs", false,
			true), Recomputable);
		typeUses = queries.register(new ComputedQueryKind<ProgramTypeUses>("session-type-uses",
			(left, right) -> left == right, null, id -> SymbolTable.nameOf(SymbolId.fromInt(id)), true), Recomputable);
		registrations = queries.register(new WrittenQueryKind<KeptRegistrationSummary>("session-registration", false,
			true), Recomputable);
		parallelSafety = new ParallelSafetyCache(queries);
		retention = queries.register(new WrittenQueryKind<FrontendTypingPhase.RetentionCache>("session-retention",
			false, true), Recomputable);
		openedStructures =
			queries.register(new WrittenQueryKind<FrontendTypingPhase.OpenedStructuresCache>("session-opened-structures",
			false, true), Recomputable);
		moduleGraphFacts = queries.register(new ComputedQueryKind<ModuleGraphFacts>("session-module-graph-facts",
			sameModuleGraphFacts, null, inputs.moduleName, true), Decides);
		reachabilities = queries.register(new ComputedQueryKind<ReachabilityCache>("session-reachability",
			(left, right) -> left == right, null, id -> SymbolTable.nameOf(SymbolId.fromInt(id)), true), Decides);
		linkedIndices = queries.register(new WrittenQueryKind<HlLinkedIndices>("session-hl-linked-indices", false,
			true), Output);
		assemblySnapshots = queries.register(new WrittenQueryKind<AssemblySnapshot>("session-assembly-snapshot", false,
			true), Recomputable);
		units = queries.register(new WrittenQueryKind<ProgramUnits.ProgramUnitsMark>("session-program-units"), Decides);
		demandGivers = queries.register(new WrittenQueryKind<compiler.semantic.EdgeGivers>("session-demand-givers"),
			Decides);
		demandIrSnapshots =
			queries.register(new WrittenQueryKind<compiler.ir.gen.IrDemandWalk.DemandIrSnapshot>("session-demand-ir",
			false, true), Recomputable);
		unitChecks = queries.register(new WrittenQueryKind<UnitCheck>("session-unit-check"), Decides);
		loweringChanges = queries.register(new WrittenQueryKind<Int>("session-lowering-changes-seen"), Decides);
		stageMemos.registerWarmCaches();
		hlFunctions.registerWarmCaches();
	}

	/** Clears non-persisted computed caches so their typed/AST values do not stay alive during query-store streaming. */
	public function clearTransientCaches():Void {
		ownerSpecializations.clear();
		typeUses.clear();
		parallelSafety.clear();
		reachabilities.clear();
		moduleGraphFacts.clear();
	}

	/** Lets go of what the session made for a next build that will not come (`CompilationContext.endSession`). */
	public function release():Void {
		clearTransientCaches();
		stageMemos.clear();
		hlFunctions.clearWarmCaches();
		objectPublication.clear();
		unitIrFacts.clear();
		demandEdges.clear();
		pipelineSnapshots.clear();
		pipelineInputs.clear();
		registrations.clear();
		retention.clear();
		openedStructures.clear();
		linkedIndices.clear();
		assemblySnapshots.clear();
		units.clear();
		demandGivers.clear();
		demandIrSnapshots.clear();
		liveRuntimeNeeds.clear();
		unitChecks.clear();
	}

	static function sameModuleGraphFacts(left:ModuleGraphFacts, right:ModuleGraphFacts):Bool
		return left == right
			|| (left.present == right.present && SessionState.sameDependencies(left.dependencies, right.dependencies)
			&& SessionState.sameDependencies(left.classes, right.classes));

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

	inline function get_registrationSummary():Null<KeptRegistrationSummary>
		return registrations.value(0);

	inline function set_registrationSummary(value:Null<KeptRegistrationSummary>):Null<KeptRegistrationSummary> {
		registrations.write(0, value);
		return value;
	}

	inline function get_retentionCache():Null<FrontendTypingPhase.RetentionCache>
		return retention.value(0);

	inline function set_retentionCache(value:Null<FrontendTypingPhase.RetentionCache>):Null<FrontendTypingPhase.RetentionCache> {
		retention.write(0, value);
		return value;
	}

	inline function get_openedStructuresCache():Null<FrontendTypingPhase.OpenedStructuresCache>
		return openedStructures.value(0);

	inline function set_openedStructuresCache(value:Null<FrontendTypingPhase.OpenedStructuresCache>):Null<FrontendTypingPhase.OpenedStructuresCache> {
		openedStructures.write(0, value);
		return value;
	}

	/** Marks `openedStructures` as modified in place so a rollback drops it instead of keeping half-mutated state. */
	public inline function changeOpenedStructuresInPlace():Void
		openedStructures.changeInPlace(0);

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

	inline function get_demandWalkGivers():Null<compiler.semantic.EdgeGivers>
		return demandGivers.value(0);

	inline function set_demandWalkGivers(value:Null<compiler.semantic.EdgeGivers>):Null<compiler.semantic.EdgeGivers> {
		demandGivers.write(0, value);
		return value;
	}

	inline function get_demandIrSnapshot():Null<compiler.ir.gen.IrDemandWalk.DemandIrSnapshot>
		return demandIrSnapshots.value(0);

	inline function set_demandIrSnapshot(value:Null<compiler.ir.gen.IrDemandWalk.DemandIrSnapshot>):Null<compiler.ir.gen.IrDemandWalk.DemandIrSnapshot> {
		demandIrSnapshots.write(0, value);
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

	/** Records the modules `slot` reached (`ReachabilityCache`), tracking each module's `moduleGraphFacts` in `queries`. */
	public function cacheReachability(queries:QueryDatabase, inputs:BuildInputs, slot:Int,
			modules:Map<String, compiler.modules.ModuleState>, names:Array<String>,
			initializationClasses:Array<String>, classes:Map<String, Array<String>>):Void {
		for (name in names) {
			var moduleId = inputs.moduleId(name),
				factSlot = moduleGraphFacts.slotFor(moduleId),
				state = modules.get(name),
				nextFact:ModuleGraphFacts = state == null ? ABSENT_GRAPH_FACTS : {
					present: true,
					dependencies: state.dependencies,
					classes: classes.get(name) ?? []
				};
			var stored = moduleGraphFacts.put(queries, moduleId, nextFact);
			if (stored != nextFact)
				moduleGraphFacts.replace(factSlot, nextFact);
		}
		reachabilities.begin(queries, slot);
		for (name in names)
			moduleGraphFacts.get(queries, inputs.moduleId(name));
		reachabilities.end(queries, slot, {
			names: names.copy(),
			initializationClasses: initializationClasses.copy()
		});
	}
}

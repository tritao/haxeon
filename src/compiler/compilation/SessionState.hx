package compiler.compilation;

import compiler.abi.RuntimeAbi.RuntimeAbiDescriptor;
import compiler.compilation.FrontendCompilation.KeptObject;
import compiler.core.QualifiedName;
import compiler.core.Source.SourceSpan;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrSymbol;
import compiler.ir.passes.inlining.IrInliner.IrInlineCache;
import compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences;
import compiler.modules.ModuleState;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.semantic.DeclarationOwners;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticProgram;
import compiler.semantic.SemanticWorkspace;
import compiler.syntax.AstFunctions;
import compiler.types.TypeRegistry;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys;
import compiler.types.typing.RetainedFromPrevious.OwnerSpecialization;
import haxe.io.Bytes;

/** The modules an entry reached in its last build, with what each depended on then. */
typedef ReachabilityCache = {
	final names:Array<String>;
	final dependencies:Map<String, Array<String>>;
	final initializationClasses:Array<String>;

	/** Each module's part of `initializationClasses`: the classes it declares, in order. */
	final classes:Map<String, Array<String>>;
}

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
 * Everything a build owns: the modules and what was derived from them, the types, the caches that define "the previous build" and
 * the backend. A build works on a copy (`copyForCandidate`), which the compiler takes on success; the state it was copied from is
 * left as it was, so it is the snapshot a rejected publication returns to.
 */
class SessionState {
	public final modules:Map<String, ModuleState> = [];

	/** Cross-module resolution over `modules`. */
	public final semanticWorkspace:SemanticWorkspace;

	public var types(default, null):TypeRegistry;
	public var genericSpecializations(default, null):GenericSpecializationRegistry;
	/** The order of the functions the last assembly started from; every copy shares it, as it is a function of their names. */
	public final assemblyOrder:FrontendCompilation.AssemblyOrder;

	/** The sorted object name order from the last assembly; shared across copies as an accelerator. */
	public final programObjectOrder:FrontendCompilation.ProgramObjectOrder;

	/** Last successfully assembled typed program; failed edits never replace it. Only its observers read it, not the next build. */
	public var lastTypedProgram:Null<TypedProgram> = null;

	/** Immutable `ProgramFacts` derived from the program of `typedDeclarations`, reused while they hold (`ProgramFacts.holdsFor`). */
	public var lastProgramFacts:Null<compiler.ir.pipeline.ProgramFacts> = null;

	/** The lifetime group of each declaration that names one (`SemanticProgram.lifetimeGroups`), kept for the backend. */
	public var lifetimeGroups:Map<String, String> = [];

	/** The declarations of `lastTypedProgram`, which the next build types against (`compiler.types.TypedDeclarations`). */
	public var typedDeclarations:Null<compiler.types.TypedDeclarations> = null;

	public var semanticProgram:Null<SemanticProgram> = null;

	/** Cached non-empty registration indices for `TypedProgramAssembler` / `ProgramTyper` across pure body edits. */
	public var registrationSummary:Null<compiler.types.typing.TypedProgramAssembler.KeptRegistrationSummary> = null;

	/** Cached whole-program IR object publication output for `FrontendIrAssemblyPhase.publishObjects`. */
	public var publishedObjectsCache:Null<FrontendIrAssemblyPhase.PublishedObjectsCache> = null;

	/** Cached kept-structures objects/printers for `FrontendIrAssemblyPhase.publishKeptStructures`. */
	public var keptStructuresCache:Null<FrontendIrAssemblyPhase.KeptStructuresCache> = null;

	/** Cached sorted program objects and anonymous-structure printers when published objects and kept structures both hit. */
	public var programObjectsCache:Null<FrontendIrAssemblyPhase.ProgramObjectsCache> = null;

	/** Cached derived string segments for `FrontendIrAssemblyPhase.pipelineInputs`. */
	public var pipelineInputsCache:Null<PipelineInputsCache> = null;

	/**
	 * The last committed non-lazy build's assembled declarations, owners and derived methods (`SemanticAssembly`): reused on
	 * warm body-only edits by patching only the rebuilt module(s) instead of sweeping all modules.
	 */
	public var assemblySnapshot:Null<compiler.semantic.SemanticAssembly.AssemblySnapshot> = null;

	/**
	 * Incremental cache for `FrontendTypingPhase.retainedFromPrevious`: per-module retention/helper summaries and reference-counted
	 * root retained generated types, refreshed only for modules whose state changed.
	 */
	public var retentionCache:Null<FrontendTypingPhase.RetentionCache> = null;

	/**
	 * The facts' revision `semanticProgram` was made at: a build reuses it while no declaration changed since
	 * (`DeclarationFacts.declarationsChangedAt`).
	 */
	public var semanticProgramAt = 0;

	/**
	 * The purity and never-returns answers over the last canonical program (`SemanticAssembly`). Every copy shares them: they are
	 * brought up to date from whatever program they were last over, and the facts they move only move forward.
	 */
	public var purity(default, null):compiler.semantic.ProgramPurity;
	public var storedPurity(default, null):compiler.semantic.StoredPurity;

	/**
	 * When the units of `unitsCheckedIn`'s modules were last checked against what they read, as a count of the facts' changes
	 * (`DeclarationFacts.changeCount`): each was current then or typed after, so only a fact changed since can have changed one
	 * (`DeclarationFacts.unitsReading`). `unitsCheckedIn` is null before any check.
	 */
	public var unitsCheckedAt:Int = 0;

	public var unitsCheckedIn:Null<Map<String, Bool>> = null;

	/** The units that check found changed: one a build does not type again (an initializer whose field is gone) stays changed. */
	public var unitsPending:Array<Int> = [];

	/**
	 * How many builds of this state pruned their modules: a module takes its last prune as it is only when that prune was the
	 * previous one (`FrontendPrunePhase.keepsPrune`), so a module the program left for a while, or one a build that was not taken
	 * pruned, is pruned again.
	 */
	public var prunes:Int = 0;

	/**
	 * The names every module's canonicalization resolves against, as `SemanticAssembly` keys them (`ProgramNames.universe`), and the
	 * build revision they took this value at: a module records the revision, so a build compares one number per module instead of
	 * the whole key.
	 */
	public var aliasUniverse:Null<String> = null;

	public var aliasUniverseRevision:Int = 0;

	/**
	 * The demand walk's roots besides the program's own bodies, as the last build had them (entry, exports, root modules): when
	 * they change, the program can stop reaching a library body, so the build walks it whole (`DemandedBodies`).
	 */
	public var demandRoots:String = "";

	/** Last committed build metadata persisted in `StoredModules` so a settled restart can verify an unchanged build without parsing. */
	public var lastBuildModuleOrder:Array<String> = [];

	public var lastBuildEntryModule:String = "";
	public var lastBuildAliasUniverseDigest:String = "";
	public var lastBuildNativeAbiTarget:String = "";
	public var lastBuildNativeOrder:Array<String> = [];
	public var lastBuildTypeDescriptors:Array<compiler.types.TypeDescriptorContents.StoredTypeDescriptor> = [];
	public var lastBuildAnonymousTypes:Array<compiler.types.TypedAst.TypedAnonymous> = [];

	/**
	 * The session's query database (`docs/design/QUERY_ENGINE.md`): the build inputs, the facts typed units read and what each
	 * unit read. Every copy shares it, as an input is set outside builds and a print only moves forward; the units' records are
	 * written in a transaction the state taken from the build commits (`committed`).
	 */
	public var queries(default, null):QueryDatabase;

	/**
	 * The database commit this state was taken at (`Compiler.adoptCandidate`): the units' records that go with its modules. A
	 * build started from it rolls the records back to it first, undoing what a build that was not taken, or a state the session
	 * left (a rejected publication), wrote.
	 */
	public var committed = 0;

	/** The facts typed units read (`DeclarationFacts`), the database's first kind. */
	public var declarationFacts(default, null):compiler.semantic.DeclarationFacts;

	/** What typing made of each module, as a query store keeps it for a restarted session (`compiler.modules.StoredModules`). */
	public var storedModules(default, null):compiler.modules.StoredModules;

	/** The last build's root result, as a query store keeps it to answer the same build after a restart (`BuildResults`). */
	public var buildResults(default, null):BuildResults;

	/** The last plain build's `PipelineSnapshot`, persisted in the query store so an unchanged restart skips the IR stages. */
	public var storedPipelineSnapshot(default, null):StoredPipelineSnapshot;

	/** Persisted per-function lowered C units (`hlc-units`), loaded lazily only when the C backend runs. */
	public var storedHlcUnits(default, null):compiler.query.StoredBackendUnits;

	/** Persisted build-level HLC manifest (`hlc-manifest`), loaded lazily only when the C backend runs. */
	public var storedHlcManifest(default, null):compiler.backend.c.StoredHlcManifest;

	/** Persisted per-function encoded Wasm bodies (`wasm-units`), loaded lazily only when the Wasm backend runs. */
	public var storedWasmUnits(default, null):compiler.query.StoredBackendUnits;

	/** Persisted build-level Wasm manifest (`wasm-manifest`), loaded lazily only when the Wasm backend runs. */
	public var storedWasmManifest(default, null):compiler.backend.wasm.incremental.StoredWasmManifest;

	/** What the builds are made from, as the database's inputs (`BuildInputs`). */
	public var inputs(default, null):BuildInputs;
	public var publishedAbi:Null<RuntimeAbiDescriptor> = null;
	public var compiledOnce = false;

	/**
	 * The session's class ids (`IrClassIds`): a class keeps its id while the session lives, so a running module's types and the
	 * dispatch tables a patch brings agree. A resumed session restores them with the module's identity.
	 */
	public var classIds:Null<compiler.ir.model.Ir.IrClassIdState> = null;

	/** The functions of a resumed live module, as it was published, until the first build replaces them. */
	public var rehydrationBaseline:Null<Map<String, Bytes>> = null;

	public var inlineCache(default, null):IrInlineCache = new IrInlineCache();

	/**
	 * The IR of each function the assembly starts from, by its name's symbol (`IrSymbol`), in the session's database: what the
	 * generator made of each typed function (`FrontendCompilation.publishFunctions`) and the functions the frontend and the
	 * assembler make (`IrStageMemos.startBuild`). An IR made again the same keeps last build's object and the revision it changed at, so
	 * whatever reads it holds. Every copy shares it: a function's IR is put again every build it is read in, from the modules of
	 * the state the build started from.
	 */
	public var irGeneration(default, null):ComputedQueryKind<IrFunction>;

	/** The functions the query store holds (ADR 0025), each written once however many kinds hold it. */
	public var storedFunctions(default, null):compiler.ir.codec.IrFunctionTable;

	/**
	 * The object of each class and structure of the typed program (`FrontendCompilation.publishObjects`) by its name's symbol, with
	 * what it was made from: put every build the program has it, made again only when that changed, and one made again the same is
	 * last build's, so what compares objects downstream finds the same object, and a structure's printer, which reads its object
	 * here, is kept.
	 */
	public var irObjects(default, null):ComputedQueryKind<KeptObject>;

	/**
	 * What each boot function (`IrProgramAssembler.staticInitializersFrom`) is made from, the typed fields it initializes, by the
	 * function's key: the same while each field is the same object, which it is while its initializer's unit is current.
	 */
	public var initializerInputs(default,
		null):ComputedQueryKind<Array<TypedField>>;

	/** Whether each structure shape is open (ADR 0040), the facts the IR generator's results read. Every copy shares it. */
	public var structureOpenness(default, null):StructureOpenness;

	/**
	 * The last flip of a structure fact this state's builds scanned their units for (`StructureOpenness.flippedAt`): a state a
	 * rollback returns to has not seen the flips of the build it abandoned, whose IR its units do not hold.
	 */
	public var structureFlipsSeen = 0;

	/**
	 * What the IR stages made of each function (`IrStageMemos`), mostly in the session's database; every copy shares it, as a memo
	 * holds only for the function object it was made from and the facts it read.
	 */
	public var stageMemos(default, null):compiler.ir.reuse.IrStageMemos;

	/** What the prune and retention read of each function's IR (`UnitIrFacts`), kept with the store; every copy shares it. */
	public var unitIrFacts(default, null):compiler.ir.reuse.IrFunctionValues<ModuleFunctionEdges.UnitIrFacts>;

	/**
	 * What the HashLink backend's steps over the final IR work out from each function (`HlFunctionQueries`), in the session's
	 * database; every copy shares it, as `stageMemos`.
	 */
	public var hlFunctions(default, null):compiler.backend.hl.incremental.HlFunctionQueries;

	/**
	 * What each function of `irGeneration` references for the static initialization order, by the same key: it holds while the
	 * function does. Every copy shares it, as `irGeneration`.
	 */
	public var staticReferences(default, null):ComputedQueryKind<IrStaticReferences>;

	/**
	 * The declaration keys of each module's canonical declarations (`ModuleDeclarationKeys`), by module id (`BuildInputs.moduleId`):
	 * put every build, the kept one while the module keeps its canonical declarations, so a build makes keys only for the modules
	 * canonicalized again. Every copy shares it.
	 */
	public var declarationKeys(default, null):ComputedQueryKind<ModuleDeclarationKeys>;

	/**
	 * What each module's parse gives the names every module sees (`ModuleNames`), by module id, and those names (`ProgramNames`), at
	 * key 0: put every build by `SemanticAssembly`, the kept ones while the modules give the same names. Every copy shares them.
	 */
	public var moduleNames(default, null):ComputedQueryKind<compiler.semantic.ProgramNames.ModuleNames>;

	public var programNames(default, null):ComputedQueryKind<compiler.semantic.ProgramNames>;

	/**
	 * The last settled prune of each module (`FrontendPrunePhase`), by module id (`BuildInputs.moduleId`), in the session's database.
	 */
	public var modulePrunes(default, null):ComputedQueryKind<FrontendPrunePhase.ModulePruneRecord>;

	/**
	 * The generic owner specializations the last builds typed, with what typing each produced (`OwnerSpecialization`), by the
	 * specialization's symbol: put every build by the typer, the kept one while nothing it read changed (`RetainedFromPrevious`).
	 * Every copy shares it.
	 */
	public var ownerSpecializations(default, null):ComputedQueryKind<OwnerSpecialization>;


	/**
	 * What the last successful plain build made its final IR and module from (see `PipelineSnapshot`). A build whose inputs are equal
	 * reuses both.
	 */
	public var pipelineSnapshot:Null<PipelineSnapshot> = null;

	/**
	 * What each declaration's types gave the program's registries in the last build that typed (`ProgramTypeUses`), by the
	 * declaration's name: the next build keeps the uses of a declaration that is the object they were made of. A value of the state
	 * the build made, replaced by each such build, so a build that is not taken leaves the one before it.
	 */
	public var programTypeUses:Map<String, compiler.types.typing.ProgramTypeUses> = [];

	/** Cached `@:parallel` closure scan results per immutable `TypedFunction` identity. */
	public var parallelSafetyCache:Null<compiler.types.analysis.ParallelSafetyChecker.ParallelSafetyCache> = null;

	/** The program's units as the last build's prune found them (`ProgramUnits`), which the next build extends; null before one. */
	public var programUnits:Null<ProgramUnits.ProgramUnitsMark> = null;

	/**
	 * The backend of this session (`BackendSession`): what turns the final IR into the artifact, with the state it keeps between
	 * builds (the HashLink assembler and lowered functions).
	 */
	public var backend:BackendSession;

	public var reachabilityCache(default, null):Map<String, ReachabilityCache> = [];

	/**
	 * The names of the modules that entered or left the program (`Compiler.update`, `Compiler.remove`) since a build last resolved
	 * again the modules whose dependencies read them (`ModuleState.resolutionReads`, `FrontendCompilation.resolveAgainAfterModuleSetChanges`).
	 */
	public var moduleSetChanges:Array<String> = [];

	/**
	 * The modules `Compiler.remove` took out since a build last moved the facts of what they declared, by name: what leaves the
	 * program with them (`SemanticAssembly.moduleSetFacts`).
	 */
	public var removedModules:Map<String, ModuleState> = [];

	public var declarationOwners(default, null):DeclarationOwners = new DeclarationOwners();

	/**
	 * Releases what only a next build would reuse, governed by `BuildRetentionPolicy.releaseTypedAfterTables`, before the
	 * backend: the modules' tokens, syntax trees, semantic models, typed and IR bodies and canonical declarations, the pipeline
	 * snapshot, the typed and semantic programs and the caches. Diagnostics and warnings stay. The modules are changed in place, even
	 * where the state they were copied from shares them: such a compile never returns to that state.
	 */
	public function releaseRetained():Void {
		releaseSyntax();
		releaseGeneratedIr();
		for (state in modules) {
			state.units.releaseTyped();
			state.units.clearTypedBodies();
			state.bodyReferences = [];
		}
		lastTypedProgram = null;
		lastProgramFacts = null;
		typedDeclarations = null;
		semanticProgram = null;
		assemblySnapshot = null;
		retentionCache = null;
		purity.clear();
		inlineCache = new IrInlineCache();
		stageMemos.clear();
		pipelineSnapshot = null;
		programTypeUses = [];
		registrationSummary = null;
		publishedObjectsCache = null;
		keptStructuresCache = null;
		programObjectsCache = null;
		pipelineInputsCache = null;
		if (parallelSafetyCache != null)
			parallelSafetyCache.clear();
		programUnits = null;
		reachabilityCache = [];
	}

	/**
	 * Releases the modules' generated IR functions, governed by `BuildRetentionPolicy.releaseGeneratedIrBeforePipeline` and
	 * `BuildRetentionPolicy.releaseCachedBeforeTargetPasses`: the passes then hold the only copy of the program. The memos keyed
	 * by those functions are emptied with them, as their keys would keep the functions alive, and so are the printers and boot
	 * functions kept with their inputs. Changes the modules and the memos in place, as `releaseRetained` does.
	 */
	public function releaseGeneratedIr():Void {
		for (state in modules)
			state.units.releaseIr();
		modulePrunes.clear();
		irGeneration.clear();
		irObjects.clear();
		initializerInputs.clear();
		staticReferences.clear();
	}

	/** Keeps the semantic program's lifetime groups, which the backend reads after the semantic program is gone. */
	public function keepLifetimeGroups():Void {
		var semantic = semanticProgram;
		if (semantic != null)
			lifetimeGroups = semantic.lifetimeGroups;
	}

	/**
	 * Releases the modules' raw tokens, parses and semantic models once semantic assembly has canonicalized them, governed by
	 * `BuildRetentionPolicy.releaseParsesAfterAssembly`: typing reads the canonical program alone, and import suggestions on an
	 * error re-parse on demand.
	 */
	public function releaseParses():Void {
		moduleNames.clear();
		programNames.clear();
		purity.clear();
		for (state in modules) {
			state.releaseParses();
			state.bodyReferences = [];
		}
	}

	/**
	 * Releases what dies when typing ends, governed by `BuildRetentionPolicy.releaseBodiesAfterTyping` (docs/adr/0038): every
	 * module's bodies, then its tokens, parses and semantic models, and the semantic program's bodies. The declarations stay,
	 * without bodies, for publication, pruning and live patching's parameter defaults; `releaseSyntax` lets the modules' go after.
	 * Changes the modules in place, as `releaseRetained` does.
	 */
	public function releaseBodies():Void {
		var semantic = semanticProgram;
		if (semantic != null)
			AstFunctions.releaseBodies(semantic.program);
		for (state in modules)
			state.releaseBodies();
		releaseParses();
	}

	/**
	 * Releases declaration-level expressions (`defaultValue`, `initializer`, metadata arguments) once typing ends, governed by
	 * `BuildRetentionPolicy.releaseExpressionsAfterTyping`, so the `syntax` lifetime group's pages empty out before publication.
	 */
	public function releaseExpressions():Void {
		declarationKeys.clear();
		var semantic = semanticProgram;
		if (semantic != null) {
			AstFunctions.releaseExpressions(semantic.program);
			for (fn in semantic.signatures)
				AstFunctions.releaseFunctionExpressions(fn);
		}
		for (state in modules)
			state.releaseExpressions();
	}

	/**
	 * Releases the modules' tokens, syntax trees, semantic models and canonical declarations once typing and publication finish,
	 * governed by `BuildRetentionPolicy.releaseSyntaxAfterTables`: the IR is assembled from the typed program. What the session
	 * keeps of them for a next build goes too: the names every module sees hold the parses, and the declaration keys the
	 * canonical declarations. Changes the modules and those kinds in place, as `releaseRetained` does.
	 */
	public function releaseSyntax():Void {
		assemblySnapshot = null;
		declarationKeys.clear();
		moduleNames.clear();
		programNames.clear();
		for (state in modules) {
			state.releaseParses();
			state.releaseCanonical();
		}
	}

	/**
	 * Releases the records only a next build reads to decide what to redo (dependency edges, the answers typed bodies
	 * relied on, the inferred signatures and declaration types), for a compile that keeps no session once its frontend has assembled
	 * the IR tables, with the facts the typed units' reads name. Changes the modules in place, as `releaseRetained` does.
	 */
	public function releaseIncrementalRecords():Void {
		assemblySnapshot = null;
		retentionCache = null;
		declarationFacts.clear();
		programUnits = null;
		purity.clear();
		for (state in modules) {
			state.bodyReferences = [];
			state.declarationTypeDigests = [];
			state.inferredSignatures = [];
			state.units.clearKeyPathUses();
			state.structures = null;
			state.resolutionReads = [];
			state.releaseLoadedText();
			state.unindexedBodies = [];
			state.canonicalConstructors = [];
			state.canonicalGeneratedFunctions = [];
			state.dependencies = [];
			state.canonicalScope = "";
			state.staticExtensionKey = "";
		}
	}

	/** A state of its own, or, given `sharing`, one sharing its query database, as a copy of it does. */
	public function new(types:TypeRegistry, genericSpecializations:GenericSpecializationRegistry,
			backend:BackendSession, ?sharing:SessionState) {
		semanticWorkspace = new SemanticWorkspace(modules);
		if (sharing == null) {
			queries = new QueryDatabase();
			declarationFacts = new compiler.semantic.DeclarationFacts(queries);
			storedPurity = queries.register(new compiler.semantic.StoredPurity());
			purity = new compiler.semantic.ProgramPurity(declarationFacts, storedPurity);
			inputs = new BuildInputs(queries);
			var symbolName = (id:Int) -> IrSymbol.at(id).name;
			var symbolKeys = compiler.query.QueryStore.QueryKeyIdentity.byName(symbolName,
				name -> IrSymbol.of(name).id);
			// The IR of a typed function is what a store keeps first (ADR 0025, the step 3 plan): after a restart, typing makes each
			// function's IR again, and the stored function comes back where it is the same, so what was made from it holds.
			var functions = storedFunctions = queries.registerTable(new compiler.ir.codec.IrFunctionTable());
			var generation = queries.register(new ComputedQueryKind<IrFunction>("ir-generation",
				IrFunctionStateEquality.same, null,
				symbolName)
				.persistAs(symbolKeys,
				new compiler.query.QueryStore.QueryValueCodec<IrFunction>((fn, _,
				output) -> output.int(functions.numberOf(fn)),
				(input, _) -> functions.loadedAt(input.int())), functions));
			irGeneration = generation;
			// An object holds typed declarations a store cannot: it is kept by its canonical encoding, so the printers made from an
			// object a restarted build makes the same hold.
			irObjects = queries.register(new ComputedQueryKind<KeptObject>("ir-objects", KeptObject.same, null,
				symbolName)
				.persistByFingerprint(symbolKeys,
				kept -> compiler.ir.codec.CanonicalIrCodec.encodeObject(kept.object)));
			initializerInputs = queries.register(new ComputedQueryKind<Array<TypedField>>("initializer-inputs",
				sameFields, null,
				symbolName));
			structureOpenness = new StructureOpenness(queries, symbolKeys);
			staticReferences = queries.register(new ComputedQueryKind<IrStaticReferences>("static-references",
				IrStaticReferences.same, (database, key) -> IrStaticReferences.of(generation.get(database, key)),
				symbolName)
				.persistAs(symbolKeys,
				new compiler.query.QueryStore.QueryValueCodec<IrStaticReferences>((references, _,
				output) -> IrStaticReferences.write(references, output),
				(input, _) -> IrStaticReferences.read(input)), functions));
			var moduleInputs = inputs;
			declarationKeys = queries.register(new ComputedQueryKind<ModuleDeclarationKeys>("declaration-keys",
				(left, right) -> left == right, null, moduleInputs.moduleName, true));
			moduleNames =
				queries.register(new ComputedQueryKind<compiler.semantic.ProgramNames.ModuleNames>("module-names",
				(left, right) -> left == right, null, moduleInputs.moduleName, true));
			programNames = queries.register(new ComputedQueryKind<compiler.semantic.ProgramNames>("program-names",
				(left, right) -> left == right, null, null, true));
			modulePrunes = queries.register(new ComputedQueryKind<FrontendPrunePhase.ModulePruneRecord>("module-prunes",
				(left, right) -> left == right, null, moduleInputs.moduleName, true));
			ownerSpecializations = queries.register(new ComputedQueryKind<OwnerSpecialization>("owner-specializations",
				(left, right) -> left == right, null, symbolName, true));
			stageMemos = new compiler.ir.reuse.IrStageMemos(queries, generation, functions,
				compiler.ir.pipeline.IrPipeline.memoDeclarations());
			unitIrFacts = ModuleFunctionEdges.UnitIrFacts.kind(queries, functions);
			storedModules = queries.register(new compiler.modules.StoredModules());
			buildResults = queries.register(new BuildResults());
			storedPipelineSnapshot = queries.register(new StoredPipelineSnapshot(functions));
			storedHlcUnits = queries.register(new compiler.query.StoredBackendUnits("hlc-units", true));
			storedHlcManifest = queries.register(new compiler.backend.c.StoredHlcManifest(functions));
			storedWasmUnits = queries.register(new compiler.query.StoredBackendUnits("wasm-units", true));
			storedWasmManifest = queries.register(new compiler.backend.wasm.incremental.StoredWasmManifest(functions));
		} else {
			queries = sharing.queries;
			declarationFacts = sharing.declarationFacts;
			storedModules = sharing.storedModules;
			buildResults = sharing.buildResults;
			storedPipelineSnapshot = sharing.storedPipelineSnapshot;
			storedHlcUnits = sharing.storedHlcUnits;
			storedHlcManifest = sharing.storedHlcManifest;
			storedWasmUnits = sharing.storedWasmUnits;
			storedWasmManifest = sharing.storedWasmManifest;
			purity = sharing.purity;
			storedPurity = sharing.storedPurity;
			inputs = sharing.inputs;
			irGeneration = sharing.irGeneration;
			storedFunctions = sharing.storedFunctions;
			irObjects = sharing.irObjects;
			initializerInputs = sharing.initializerInputs;
			structureOpenness = sharing.structureOpenness;
			staticReferences = sharing.staticReferences;
			declarationKeys = sharing.declarationKeys;
			moduleNames = sharing.moduleNames;
			programNames = sharing.programNames;
			modulePrunes = sharing.modulePrunes;
			ownerSpecializations = sharing.ownerSpecializations;
			stageMemos = sharing.stageMemos;
			unitIrFacts = sharing.unitIrFacts;
		}
		assemblyOrder = sharing == null ? new FrontendCompilation.AssemblyOrder() : sharing.assemblyOrder;
		programObjectOrder = sharing == null
			? new FrontendCompilation.ProgramObjectOrder() : sharing.programObjectOrder;
		hlFunctions = sharing == null ? new compiler.backend.hl.incremental.HlFunctionQueries(queries,
			stageMemos.stageFacts, stageMemos.functions, stageMemos.table) : sharing.hlFunctions;
		this.types = types;
		this.genericSpecializations = genericSpecializations;
		this.backend = backend;
	}

	/**
	 * The state a build works on: everything a build changes is copied (a module is copied when it is first written,
	 * `writableState`), so this state stays what it was whatever the build does. The backend is `startingBackend` when given, which
	 * the build takes as its own (`BackendSession.forCandidate`).
	 */
	public function copyForCandidate(?startingBackend:BackendSession):SessionState {
		// A build starts from the records this state was taken with: what a build that was not taken wrote is undone.
		queries.rollBack(committed);
		var result = new SessionState(types.copy(), genericSpecializations.copy(),
			(startingBackend == null ? backend : startingBackend).forCandidate(), this);
		for (name => state in modules)
			result.modules.set(name, state);
		result.lastTypedProgram = lastTypedProgram;
		result.lastProgramFacts = lastProgramFacts;
		result.structureFlipsSeen = structureFlipsSeen;
		result.lifetimeGroups = lifetimeGroups;
		result.typedDeclarations = typedDeclarations;
		result.semanticProgram = semanticProgram;
		result.assemblySnapshot = assemblySnapshot;
		result.retentionCache = retentionCache;
		result.semanticProgramAt = semanticProgramAt;
		result.unitsCheckedAt = unitsCheckedAt;
		result.unitsCheckedIn = unitsCheckedIn;
		result.unitsPending = unitsPending;
		result.prunes = prunes;
		result.aliasUniverse = aliasUniverse;
		result.aliasUniverseRevision = aliasUniverseRevision;
		result.demandRoots = demandRoots;
		result.lastBuildModuleOrder = lastBuildModuleOrder;
		result.lastBuildEntryModule = lastBuildEntryModule;
		result.lastBuildAliasUniverseDigest = lastBuildAliasUniverseDigest;
		result.lastBuildNativeAbiTarget = lastBuildNativeAbiTarget;
		result.lastBuildNativeOrder = lastBuildNativeOrder;
		result.lastBuildTypeDescriptors = lastBuildTypeDescriptors;
		result.lastBuildAnonymousTypes = lastBuildAnonymousTypes;
		result.publishedAbi = publishedAbi;
		result.compiledOnce = compiledOnce;
		result.classIds = classIds;
		result.committed = committed;
		result.rehydrationBaseline = rehydrationBaseline;
		result.inlineCache = inlineCache.copy();
		result.pipelineSnapshot = pipelineSnapshot;
		result.programTypeUses = programTypeUses;
		result.registrationSummary = registrationSummary;
		result.publishedObjectsCache = publishedObjectsCache;
		result.keptStructuresCache = keptStructuresCache;
		result.programObjectsCache = programObjectsCache;
		result.pipelineInputsCache = pipelineInputsCache;
		result.parallelSafetyCache = parallelSafetyCache;
		result.programUnits = programUnits;
		result.reachabilityCache = reachabilityCache.copy();
		result.moduleSetChanges = moduleSetChanges.copy();
		result.removedModules = removedModules.copy();
		result.declarationOwners = declarationOwners.copy();
		return result;
	}

	/** Whether two lists hold the same typed fields, in order: a typed field is never changed once made. */
	static function sameFields(left:Array<TypedField>, right:Array<TypedField>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/**
	 * A state with this one's sources and nothing a build left in it: what a first build of the same text starts from. The frontend's
	 * reuse check (`--check-reuse`) builds the program on it and compares.
	 */
	public function freshFromSources():SessionState {
		var result = new SessionState(new TypeRegistry(), new GenericSpecializationRegistry(), backend.forCandidate());
		for (name => state in modules) {
			var fresh = new ModuleState(name, state.source);
			fresh.packageCode = state.packageCode;
			result.modules.set(name, fresh);
		}
		return result;
	}

	/** The module `name`, copied first when it is still the one `rollback` holds, so a build never writes a module it shares. */
	public function writableState(name:String, rollback:Map<String, ModuleState>):ModuleState {
		var state:ModuleState = modules.get(name);
		if (rollback.get(name) == state) {
			state = state.copy();
			modules.set(name, state);
		}
		return state;
	}

	/** The function a program of the entry module starts at; an analysis without an entry gives the name a program would. */
	public function executableEntryPoint(entryModule:String):String {
		if (entryModule == compiler.modules.ModuleReachability.NO_ENTRY)
			return "main";
		var state:ModuleState = modules.get(entryModule);
		if (state.ast == null && state.outline != null)
			return state.outline.entryPoint;
		var ast = state.parsedAst();
		for (fn in ast.functions)
			if (fn.name == "main")
				return "main";
		for (classDecl in ast.classes)
			for (method in classDecl.methods)
				if (method.name == "main" && method.isStatic)
					return ModuleCanonicalizer.typePath(entryModule, ast.packageName, classDecl.name,
						classDecl.visibility) + ".main";
		return "main";
	}

	/**
	 * Where a missing entry point is reported: at the entry module's type named as the module, as Haxe reports `-main Main` at
	 * class Main, else at the module's first declaration, else at the start of its file.
	 */
	public function executableEntrySpan(entryModule:String):Null<SourceSpan> {
		// An analysis without an entry requires none, so has no missing entry point to report.
		if (entryModule == compiler.modules.ModuleReachability.NO_ENTRY)
			return null;
		var state:ModuleState = modules.get(entryModule);
		if (state.ast == null && state.outline != null)
			return new SourceSpan(state.source, 0, 0);
		var ast = state.parsedAst(),
			typeName = QualifiedName.last(entryModule);
		for (classDecl in ast.classes)
			if (classDecl.name == typeName)
				return classDecl.span;
		var first:Null<SourceSpan> = null;
		function consider(span:SourceSpan) {
			var current = first;
			if (current == null || span.start < current.start)
				first = span;
		}
		for (classDecl in ast.classes)
			consider(classDecl.span);
		for (fn in ast.functions)
			consider(fn.span);
		for (enumDecl in ast.enums)
			consider(enumDecl.span);
		for (abstractDecl in ast.abstracts)
			consider(abstractDecl.span);
		for (interfaceDecl in ast.interfaces)
			consider(interfaceDecl.span);
		for (alias in ast.aliases)
			consider(alias.span);
		return first ?? new SourceSpan(state.source, 0, 0);
	}

	/** The modules reachable for `key`, the entry and the roots of a build (`FrontendCompilation`). */
	public function cachedReachability(key:String):Null<ReachabilityCache>
		return reachabilityCache.get(key);

	/** Whether two lists of names are the same, in order: a module's dependencies as `cached` recorded them, or its classes. */
	public static function sameDependencies(cached:Null<Array<String>>, dependencies:Array<String>):Bool {
		if (cached == dependencies)
			return true;
		if (cached == null || cached.length != dependencies.length)
			return false;
		for (index in 0...dependencies.length)
			if (cached[index] != dependencies[index])
				return false;
		return true;
	}

	public function cacheReachability(key:String, names:Array<String>, initializationClasses:Array<String>,
			classes:Map<String, Array<String>>):Void {
		var dependencies:Map<String, Array<String>> = [];
		for (name in names) {
			var state = modules.get(name);
			// A module's dependencies are replaced whole when it is analyzed again, never changed in place.
			if (state != null)
				dependencies.set(name, state.dependencies);
		}
		reachabilityCache.set(key, {
			names: names.copy(),
			dependencies: dependencies,
			initializationClasses: initializationClasses.copy(),
			classes: classes
		});
	}
}

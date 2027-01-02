package compiler.compilation;

import compiler.compilation.BackendRegistry.BackendAbiBaseline;
import compiler.compilation.FrontendCompilation.KeptObject;
import compiler.core.InternalError;
import compiler.core.QualifiedName;
import compiler.core.Source.SourceSpan;
import compiler.ir.IrFunction;
import compiler.ir.IrSymbol;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences;
import compiler.modules.ModuleState;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.semantic.CanonicalModule;
import compiler.semantic.CanonicalModule.CanonicalModuleProvider;
import compiler.semantic.DeclarationOwners;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.semantic.SemanticProgram;
import compiler.semantic.SemanticWorkspace;
import compiler.syntax.AstFunctions;
import compiler.types.TypeRegistry;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys;
import compiler.types.typing.RetainedFromPrevious.OwnerSpecialization;
import std.bytes.Bytes;

/**
 * Everything a build owns: the modules and what was derived from them, the types, the caches that define "the previous build" and
 * the backend. A build works on a copy (`copyForCandidate`), which the compiler takes on success; the state it was copied from is
 * left as it was, so it is the snapshot a rejected publication returns to.
 */
class SessionState {
	public final modules:Map<String, ModuleState>;

	/** Cross-module resolution over `modules`. */
	public final semanticWorkspace:SemanticWorkspace;

	/**
	 * The semantic models an editor's queries make in a session whose builds make none (`compiler.semantic.EditorModels`), off
	 * until one queries it; every copy shares them, as they are checked against the syntax and input revision they were made from.
	 */
	public final editorModels:compiler.semantic.EditorModels;

	public var types(default, null):TypeRegistry;

	/** The snapshot stays frozen while its candidate runs. A build that stops before typing need not
	 * copy all specialization names. Detach before handing the mutable registry to any caller, including
	 * the typer that creates parallel workers. A candidate of a candidate can use the same frozen input.
	 */
	var specializations:GenericSpecializationRegistry;
	var inheritedSpecializations:Bool;
	public var genericSpecializations(get, never):GenericSpecializationRegistry;

	function get_genericSpecializations():GenericSpecializationRegistry {
		if (inheritedSpecializations) {
			specializations = specializations.copy();
			inheritedSpecializations = false;
		}
		return specializations;
	}

	/** The last assembly's order. Copies share it and validate module versions before reusing bodies. */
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

	/**
	 * The facts' revision `semanticProgram` was made at: a build reuses it while no declaration changed since
	 * (`DeclarationFacts.declarationsChangedAt`).
	 */
	public var semanticProgramAt = 0;

	/**
	 * Functions re-typed via `AnalysisTransaction.trySingleFileBodyFastPath` whose `DeclarationReads` were not
	 * yet published to `declarationFacts`, keyed by module -> unit name. Cleared on full frontend adoption or
	 * once re-typed with reads recorded in `trySingleFileClassMemberFastPath`. `copyForCandidate` leaves it behind: a
	 * candidate starts with none, and the state it was copied from keeps its own for a build that is not taken.
	 */
	public var fastBodyRetypedUnits:Map<String, Map<String, Bool>> = [];

	/** Records that the body fast path typed `unitNames` of `moduleName` again (`fastBodyRetypedUnits`). */
	public function recordFastBodyRetyped(moduleName:String, unitNames:Array<String>):Void {
		if (unitNames.length == 0)
			return;
		var units = fastBodyRetypedUnits.get(moduleName);
		if (units == null) {
			units = [];
			fastBodyRetypedUnits.set(moduleName, units);
		}
		for (name in unitNames)
			units.set(name, true);
	}

	/**
	 * Takes the units `recordFastBodyRetyped` recorded, leaving none. For a caller that has published their reads; one that can
	 * still fail reads `fastBodyRetypedUnits` and consumes only once it cannot.
	 */
	public function consumeFastBodyRetyped():Map<String, Map<String, Bool>> {
		var recorded = fastBodyRetypedUnits;
		fastBodyRetypedUnits = [];
		return recorded;
	}

	/**
	 * The purity and never-returns answers over the last canonical program (`SemanticAssembly`), backed transactionally by
	 * `QueryDatabase` (`StoredPurity` for per-node dependency records and `ReadFilter`, `WrittenQueryKind<PurityAnswers>` for
	 * committed answers). Every copy shares it, and `undoUntaken` / `QueryDatabase.rollBack` restores both kinds automatically.
	 */
	public var purity(default, null):compiler.semantic.ProgramPurity;

	/**
	 * Lets the purity answers go, for a build that keeps no session: drops the database records and incremental graph without
	 * mutating any `ProgramFacts` maps already handed to the typer.
	 */
	function releasePurity():Void
		purity.clear();

	/** What the last build of this state recorded for the next to compare against (`LastBuild`). */
	public var lastBuild(default, null):LastBuild;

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

	/** What the builds are made from, as the database's inputs (`BuildInputs`). */
	public var inputs(default, null):BuildInputs;
	public var publishedAbi:Null<BackendAbiBaseline> = null;
	public var compiledOnce = false;

	/**
	 * Whether the build under way makes the whole program: the session's first, with no module restored from a query store.
	 * For what a single restored module already needs: a build compares what it restored with the program as it now is, so
	 * `SemanticAssembly` then tracks what reads each declaration even without a session. How much of the program the build
	 * makes, which is what its memory follows, is `buildsMostOfProgram`.
	 */
	public function buildsFromNothing():Bool
		return !compiledOnce && !storedModules.restoredAny();

	/**
	 * Whether the build under way makes most of the program: the session's first, with at most a minority of its modules
	 * restored. A compilation unit cache gives nearly every build the standard library, which leaves the program's own modules
	 * to make, and the memory of making them, as a build from nothing does (`PhaseCollections`). For whether anything at all
	 * was restored, it is `buildsFromNothing`.
	 */
	public function buildsMostOfProgram():Bool
		return !compiledOnce && storedModules.restoredCount() * 2 < modules.size();

	/**
	 * The session's class ids (`IrClassIds`): a class keeps its id while the session lives, so a running module's types and the
	 * dispatch tables a patch brings agree. A resumed session restores them with the module's identity.
	 */
	public var classIds:Null<compiler.ir.Ir.IrClassIdState> = null;

	/** The functions of a resumed live module, as it was published, until the first build replaces them. */
	public var rehydrationBaseline:Null<Map<String, Bytes>> = null;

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

	/** The program's facts the IR generator's results read: structure openness (ADR 0040), owners. Every copy shares it. */
	public var loweringFacts(default, null):LoweringFacts;

	/**
	 * The last change of a lowering fact this state's builds scanned their units for (`LoweringFacts.changedAt`), 0 for none: a
	 * written value of the session's database (`SessionScope.loweringChanges`), so a state a rollback returns to has not seen the
	 * changes of the build it abandoned, whose IR its units do not hold.
	 */
	public var loweringChangesSeen(get, set):Int;

	function get_loweringChangesSeen():Int
		return sessionScope.loweringChanges.value(0) ?? 0;

	function set_loweringChangesSeen(value:Int):Int {
		sessionScope.loweringChanges.write(0, value);
		return value;
	}

	/**
	 * What only the session's next build reads (`SessionScope`). Builds reach it through `CompilationContext.session`, which is null
	 * when the compile keeps no session, so they cannot write it then; the compiler that owns the session reads it as
	 * `Compiler.sessionScope`. Every copy shares it, as all of it is in the session's database, which rolls it back with the state.
	 */
	@:allow(compiler.Compiler)
	@:allow(compiler.CompilerBase)
	@:allow(compiler.compilation.CompilationContext)
	@:allow(compiler.modules.UnitSelector)
	public final sessionScope:SessionScope;

	/**
	 * What each function of `irGeneration` references for the static initialization order, by the same key: it holds while the
	 * function does. Every copy shares it, as `irGeneration`.
	 */
	public var staticReferences(default, null):ComputedQueryKind<IrStaticReferences>;

	final staticRefsPool = new compiler.core.ColdIntPool();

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
	 * The canonical declarations of each module (`CanonicalModule`), by module id (`BuildInputs.moduleId`): populated in parallel
	 * batches by `SemanticAssembly` or computed on demand via `get` for lazy modules. Dropped automatically on rollback
	 * (`ofState = true`). Every copy shares it.
	 */
	public var canonicalModules(default, null):ComputedQueryKind<CanonicalModule>;

	/** The program's alias universe string at key 0, read by `canonicalModules` so a universe change invalidates them. */
	public var aliasUniverse(default, null):ComputedQueryKind<String>;

	/** Active assembly's on-demand canonicalizer callback, shared across candidate copies with `canonicalModules`. */
	public final canonicalProvider:CanonicalModuleProvider;

	/** The kept canonical form of module `name`, or null if not currently canonicalized in this session. */
	public inline function canonicalOf(name:String):Null<CanonicalModule>
		return canonicalModules.kept(inputs.moduleId(name));

	/** The canonical form of module `name`, computing it on demand through `canonicalModules` if not current. */
	public inline function requireCanonical(name:String):CanonicalModule
		return canonicalModules.get(queries, inputs.moduleId(name));

	/** The canonical classes of module `name`, or an empty list if the module is not currently canonicalized. */
	public inline function canonicalClassesOf(name:String):Array<compiler.syntax.Ast.AstClass> {
		var canonical = canonicalOf(name);
		return canonical == null ? CanonicalModule.EMPTY.classes : canonical.classes;
	}

	/** The settled prunes of the last build that pruned (`FrontendPrunePhase`). */
	public var pruneLedger:PruneLedger;

	/**
	 * The backend of this session (`BackendSession`): what turns the final IR into the artifact, with the state it keeps between
	 * builds (the HashLink assembler and lowered functions).
	 */
	public var backend:BackendSession;
	public final backendRegistry:Null<compiler.compilation.BackendRegistry>;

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

	@:allow(compiler.driver.CompilerMemoryCensus)
	public var declarationOwners(default, null):DeclarationOwners;

	/**
	 * Releases the build data only a next build would read again, governed by `BuildRetentionPolicy.releaseTypedAfterTables`,
	 * before the backend: the modules' tokens, syntax trees, semantic models, typed and IR bodies and canonical declarations, and
	 * the typed and semantic programs. Diagnostics and warnings stay. The session scope (`SessionScope`) has nothing to release, as
	 * such a build never reaches it. The modules are changed in place, even where the state they were copied from shares them:
	 * such a compile never returns to that state.
	 */
	public function releaseRetained():Void {
		releaseSyntax();
		releaseGeneratedIr();
		for (state in modules) {
			state.units.releaseTyped();
			state.units.clearTypedBodies();
		}
		releaseTypedProgram();
		semanticProgram = null;
		releasePurity();
	}

	/** Lets go of the session a build kept for its compilation units alone, once they are saved (`CompilationContext.endSession`). */
	public function endSession():Void {
		sessionScope.release();
		storedModules.releaseLoaded();
		for (state in modules)
			state.releaseSessionRecord();
		queries.releaseLoaded();
	}

	/** Lets the last typed program go, with its facts and the declarations the next build would type against. */
	public function releaseTypedProgram():Void {
		lastTypedProgram = null;
		lastProgramFacts = null;
		typedDeclarations = null;
	}

	/**
	 * Releases the modules' generated IR functions, governed by `BuildRetentionPolicy.releaseGeneratedIrBeforePipeline` and
	 * `BuildRetentionPolicy.releaseCachedBeforeTargetPasses`: the passes then hold the only copy of the program. The memos keyed
	 * by those functions are emptied with them, as their keys would keep the functions alive, and so are the printers and boot
	 * functions kept with their inputs. Changes the modules and the memos in place, as `releaseRetained` does. The objects a session
	 * publishes as wholes (`SessionScope.objectPublication`) are not among them: a build that releases this keeps no session.
	 */
	public function releaseGeneratedIr():Void {
		assemblyOrder.releaseFunctions();
		programObjectOrder.release();
		for (state in modules)
			state.units.releaseIr();
		pruneLedger = PruneLedger.EMPTY;
		irGeneration.clear();
		irObjects.clear();
		initializerInputs.clear();
		staticReferences.clear();
		staticRefsPool.clear();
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
		releasePurity();
		for (state in modules)
			state.releaseParses();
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
		for (state in modules) {
			state.releaseBodies();
			var canonical = canonicalOf(state.name);
			if (canonical != null)
				canonical.releaseBodies();
		}
		releaseParses();
	}

	/**
	 * Holds packed the syntax bodies the session keeps (`AstBody.pack`): every module's parses and canonical declarations, and
	 * the semantic program's; and the functions the backend lowered (`HashLinkBackendSession.packLowered`), which the bytes
	 * returned leave out. Few of them are read by the next build, and one that is unpacks itself. Called between builds,
	 * when no thread reads a body: by the session's host once a build's requester has its answer
	 * (`CompilerSession.betweenBuilds`), else by the next build before it starts. Returns the bytes that freed.
	 */
	public function packBodies():Int {
		if (!sessionScope.bodiesToPack)
			return 0;
		sessionScope.bodiesToPack = false;
		var scratch = new compiler.core.Lz4Scratch(),
			names = new compiler.core.SharedNames(),
			freed = 0,
			semantic = semanticProgram;
		if (semantic != null)
			freed += AstFunctions.packBodies(semantic.program, scratch, names);
		for (state in modules) {
			freed += state.packBodies(scratch, names);
			var canonical = canonicalOf(state.name);
			if (canonical != null)
				freed += canonical.packBodies(scratch, names);
		}
		backend.packLowered(scratch);
		return freed;
	}

	/** Releases the scratch the session's database and IR stages hold only while a build runs. */
	public function releaseScratch():Void {
		sessionScope.releaseScratch();
		queries.releaseScratch();
	}

	/**
	 * Settles what a build kept, for a host with a moment between builds once the requester has its answer
	 * (`CompilerSession.betweenBuilds`): packs the IR forms and syntax bodies, lets go of the canonicalizer, which holds the build
	 * it belongs to, seals the facts' read filters and releases the scratch. The calling thread's scratch is the host's to release.
	 */
	public function sealBetweenBuilds():Void {
		sessionScope.packedBetweenBuilds = true;
		sessionScope.stageMemos.pack();
		packBodies();
		canonicalProvider.compute = null;
		declarationFacts.sealFilters();
		purity.stored.sealFilters();
		releaseScratch();
	}

	/**
	 * Goes through what the state keeps packed and in columns, for a `ColdArena` to take: call it inside `ColdArena.during`. What
	 * only the backend or the host holds is theirs to go through: the HashLink backend's lowered functions
	 * (`HashLinkBackendSession.keepLoweredCold`), the sources' texts (`Compiler.keepSourcesCold`) and the process's tables.
	 */
	public function keepCold():Void {
		sessionScope.keepCold();
		queries.releaseScratch();
		if (compiler.core.ColdArena.active() != null) {
			staticReferences.eachValue(refs -> refs.packCold(staticRefsPool));
			staticRefsPool.keepCold();
		}
		storedFunctions.keepCold();
		packBodies();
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
		for (state in modules) {
			var canonical = canonicalOf(state.name);
			if (canonical != null)
				canonical.releaseExpressions();
		}
	}

	/**
	 * Releases the modules' tokens, syntax trees, semantic models and canonical declarations once typing and publication finish,
	 * governed by `BuildRetentionPolicy.releaseSyntaxAfterTables`: the IR is assembled from the typed program. What the session
	 * keeps of them for a next build goes too: the names every module sees hold the parses, and the declaration keys the
	 * canonical declarations. Changes the modules and those kinds in place, as `releaseRetained` does.
	 */
	public function releaseSyntax():Void {
		sessionScope.assemblySnapshot = null;
		declarationKeys.clear();
		moduleNames.clear();
		programNames.clear();
		canonicalModules.clear();
		aliasUniverse.clear();
		canonicalProvider.compute = null;
		for (state in modules) {
			state.releaseParses();
			state.releaseCanonical();
		}
	}

	/**
	 * Releases what the frontend recorded of the modules and the facts once it has assembled the IR tables, governed by
	 * `BuildRetentionPolicy.releaseTypedAfterTables`: the facts the typed units' reads name, and each module's build-scoped
	 * dependencies, loaded text and canonical forms. Every build makes these as it goes; what only a next build reads
	 * (`ModuleSessionRecord`, `SessionScope`) is never written without a session, so it has none of that to release. Changes
	 * the modules in place, as `releaseRetained` does.
	 */
	public function releaseFrontendRecords():Void {
		declarationFacts.clear();
		canonicalModules.clear();
		aliasUniverse.clear();
		canonicalProvider.compute = null;
		releasePurity();
		for (state in modules) {
			state.releaseLoadedText();
			state.dependencies = [];
		}
	}

	/** A state of its own, or, given `sharing`, one sharing its query database, as a copy of it does. */
	public function new(types:TypeRegistry, genericSpecializations:GenericSpecializationRegistry,
			backend:BackendSession, ?sharing:SessionState, ?backendRegistry:compiler.compilation.BackendRegistry) {
		// Copy the backing arrays directly. Both workspaces can mutate their map, while writableState
		// detaches only the module records a build changes.
		modules = sharing == null ? [] : sharing.modules.copy();
		if (sharing == null) {
			queries = new QueryDatabase();
			declarationFacts = new compiler.semantic.DeclarationFacts(queries);
			var storedPurity = queries.register(new compiler.semantic.StoredPurity(queries, declarationFacts), Decides);
			var purityAnswers =
				queries.register(new compiler.query.WrittenQueryKind<compiler.semantic.ProgramPurity.PurityAnswers>("program-purity-answers"),
				Decides);
			purity = new compiler.semantic.ProgramPurity(declarationFacts, storedPurity, purityAnswers);
			inputs = new BuildInputs(queries);
			var symbolName = (id:Int) -> IrSymbol.at(id).name;
			var symbolKeys = compiler.query.QueryStore.QueryKeyIdentity.byName(symbolName,
				name -> IrSymbol.of(name).id);
			// The IR of a typed function is what a store keeps first (ADR 0025, the step 3 plan): after a restart, typing makes each
			// function's IR again, and the stored function comes back where it is the same, so what was made from it holds.
			var functions = queries.registerTable(new compiler.ir.codec.IrFunctionTable());
			storedFunctions = functions;
			var generation = queries.register(new ComputedQueryKind<IrFunction>("ir-generation",
				IrFunctionStateEquality.same, null,
				symbolName)
				.persistAs(symbolKeys,
				new compiler.query.QueryStore.QueryValueCodec<IrFunction>((fn, _,
				output) -> output.int(functions.numberOf(fn)),
				(input, _) -> functions.loadedAt(input.int())), functions), Recomputable);
			irGeneration = generation;
			// An object holds typed declarations a store cannot: it is kept by its canonical encoding, so the printers made from an
			// object a restarted build makes the same hold.
			irObjects = queries.register(new ComputedQueryKind<KeptObject>("ir-objects", KeptObject.same, null,
				symbolName)
				.persistByFingerprint(symbolKeys,
				kept -> compiler.ir.codec.CanonicalIrCodec.encodeObject(kept.object)), Recomputable);
			var objectPublication = new FrontendIrAssemblyPhase.ObjectPublication(queries);
			initializerInputs = queries.register(new ComputedQueryKind<Array<TypedField>>("initializer-inputs",
				sameFields, null,
				symbolName), Recomputable);
			loweringFacts = new LoweringFacts(queries, symbolKeys);
			staticReferences = queries.register(new ComputedQueryKind<IrStaticReferences>("static-references",
				IrStaticReferences.same, (database, key) -> IrStaticReferences.of(generation.get(database, key)),
				symbolName)
				.persistAs(symbolKeys,
				new compiler.query.QueryStore.QueryValueCodec<IrStaticReferences>((references, _,
				output) -> IrStaticReferences.write(references, output),
				(input, _) -> IrStaticReferences.read(input)), functions), Decides);
			var moduleInputs = inputs;
			declarationKeys = queries.register(new ComputedQueryKind<ModuleDeclarationKeys>("declaration-keys",
				(left, right) -> left == right, null, moduleInputs.moduleName, true), Recomputable);
			moduleNames =
				queries.register(new ComputedQueryKind<compiler.semantic.ProgramNames.ModuleNames>("module-names",
				(left, right) -> left == right, null, moduleInputs.moduleName, true), Recomputable);
			programNames = queries.register(new ComputedQueryKind<compiler.semantic.ProgramNames>("program-names",
				(left, right) -> left == right, null, null, true), Recomputable);
			var provider = new CanonicalModuleProvider();
			canonicalProvider = provider;
			aliasUniverse = queries.register(new ComputedQueryKind<String>("alias-universe",
				(left, right) -> left == right, null, null, true), Decides);
			canonicalModules = queries.register(new ComputedQueryKind<CanonicalModule>("canonical-modules",
				(left, right) -> left == right, (db, id) -> {
					var compute = provider.compute;
					if (compute == null)
						throw new InternalError('canonical module "${moduleInputs.moduleName(id)}" requested without an active assembly');
					return compute(db, id);
				}, moduleInputs.moduleName, true), Recomputable);
			var ownerSpecializations =
				queries.register(new ComputedQueryKind<OwnerSpecialization>("owner-specializations",
				(left, right) -> left == right, null, symbolName, true), Recomputable);
			var stageMemos = new compiler.ir.reuse.IrStageMemos(queries, generation, functions,
				compiler.ir.pipeline.IrPipeline.memoDeclarations());
			var unitIrFacts = ModuleFunctionEdges.UnitIrFacts.kind(queries, functions);
			var demandEdges = new compiler.ir.reuse.IrFunctionValues<compiler.ir.analysis.IrEdges>(queries,
				"demand-ir-edges", compiler.ir.analysis.IrEdges.same)
				.keepingLatest()
				.persistAs(functions,
				new compiler.query.QueryStore.QueryValueCodec<compiler.ir.analysis.IrEdges>((edges, _,
				output) -> compiler.ir.analysis.IrEdges.write(edges, functions, output),
				(input, _) -> compiler.ir.analysis.IrEdges.read(functions, input)));
			storedModules = queries.register(new compiler.modules.StoredModules(), Decides);
			buildResults = queries.register(new BuildResults(), Output);
			var storedPipelineSnapshot = queries.register(new StoredPipelineSnapshot(functions), Output);
			// Registered last, as it always was: the database numbers its kinds in order.
			var backendCaches = backendRegistry == null ? null : backendRegistry.createSessionCaches(queries,
				stageMemos, functions);
			sessionScope = new SessionScope(queries, inputs, stageMemos, objectPublication,
				ownerSpecializations, storedPipelineSnapshot, unitIrFacts, demandEdges, backendCaches);
		} else {
			queries = sharing.queries;
			declarationFacts = sharing.declarationFacts;
			purity = sharing.purity;
			storedModules = sharing.storedModules;
			buildResults = sharing.buildResults;
			sessionScope = sharing.sessionScope;
			inputs = sharing.inputs;
			irGeneration = sharing.irGeneration;
			storedFunctions = sharing.storedFunctions;
			irObjects = sharing.irObjects;
			initializerInputs = sharing.initializerInputs;
			loweringFacts = sharing.loweringFacts;
			staticReferences = sharing.staticReferences;
			declarationKeys = sharing.declarationKeys;
			moduleNames = sharing.moduleNames;
			programNames = sharing.programNames;
			canonicalModules = sharing.canonicalModules;
			aliasUniverse = sharing.aliasUniverse;
			canonicalProvider = sharing.canonicalProvider;
		}
		pruneLedger = sharing == null ? PruneLedger.EMPTY : sharing.pruneLedger;
		assemblyOrder = sharing == null ? new FrontendCompilation.AssemblyOrder() : sharing.assemblyOrder;
		programObjectOrder = sharing == null
			? new FrontendCompilation.ProgramObjectOrder() : sharing.programObjectOrder;
		this.types = types;
		specializations = genericSpecializations;
		inheritedSpecializations = sharing != null;
		lastBuild = sharing == null ? new LastBuild() : sharing.lastBuild.copy();
		declarationOwners = sharing == null ? new DeclarationOwners() : sharing.declarationOwners.copy();
		this.backend = backend;
		this.backendRegistry = backendRegistry;
		editorModels = sharing == null ? new compiler.semantic.EditorModels(queries) : sharing.editorModels;
		semanticWorkspace = new SemanticWorkspace(modules, editorModels, typedProgram,
			sharing == null ? null : sharing.semanticWorkspace.nameIndexes);
		// A copy takes its modules from the state it copies; the helper module is one of them.
		if (sharing == null)
			modules.set(compiler.modules.SharedHelperModule.NAME, compiler.modules.SharedHelperModule.make());
	}

	/** The program the last build typed, as the editor's models read it (`SemanticWorkspace.typedProgram`). */
	function typedProgram():Null<TypedProgram>
		return lastTypedProgram;

	/**
	 * The state a build works on: everything a build changes is copied (a module is copied when it is first written,
	 * `writableState`), so this state stays what it was whatever the build does. The backend is `startingBackend` when given, which
	 * the build takes as its own (`BackendSession.forCandidate`).
	 */
	public function copyForCandidate(?startingBackend:BackendSession):SessionState {
		undoUntaken();
		var result = new SessionState(types.copy(), specializations,
			(startingBackend == null ? backend : startingBackend).forCandidate(), this, backendRegistry);
		result.lastTypedProgram = lastTypedProgram;
		result.lastProgramFacts = lastProgramFacts;
		result.lifetimeGroups = lifetimeGroups;
		result.typedDeclarations = typedDeclarations;
		result.semanticProgram = semanticProgram;
		result.semanticProgramAt = semanticProgramAt;
		result.publishedAbi = publishedAbi;
		result.compiledOnce = compiledOnce;
		result.classIds = classIds;
		result.committed = committed;
		result.rehydrationBaseline = rehydrationBaseline;
		result.moduleSetChanges = moduleSetChanges.copy();
		result.removedModules = removedModules.copy();
		return result;
	}

	/** Registers rollback and commit closures for an in-place `DeclarationIndex.patchClasses` on this candidate build. */
	public function registerDeclarationPatch(@:escaping rollback:() -> Void, @:escaping commit:() -> Void):Void {
		sessionScope.pendingDeclarationRollback = rollback;
		sessionScope.pendingDeclarationCommit = commit;
	}

	/**
	 * Returns the session's database to the records this state was taken with (`committed`): what a build started from it wrote and
	 * no commit took is undone, the session scope's written values with the rest (`SessionScope`). A build starts with it, and a
	 * build that fails or is dropped ends with it, so the state reads as it was taken.
	 */
	public function undoUntaken():Void {
		var rollback = sessionScope.pendingDeclarationRollback;
		sessionScope.pendingDeclarationCommit = null;
		if (rollback != null) {
			sessionScope.pendingDeclarationRollback = null;
			rollback();
		}
		if (queries.rollBack(committed, true))
			sessionScope.stageMemos.onRollback();
	}

	/** The `irGeneration` keys of the functions the modules' units hold the IR of, or held the IR of before a release. */
	public function heldFunctionKeys():Map<Int, Bool> {
		var held:Map<Int, Bool> = [];
		for (module in modules)
			for (name => unit in module.units.all)
				if (unit.ir != null || (unit.typed != null && !unit.irDeferred))
					held.set(IrSymbol.of(name).id, true);
		return held;
	}

	/**
	 * Drops what this state, a build's that is about to be taken, keeps of the modules `previous`, the state it was made from, had
	 * removed (`Compiler.removeModule`): nothing asks for it again, so no sweep of what builds use would find it. What another
	 * module declares now, as a type moved to it does, stays, and so does what is numbered by name for the session or the process
	 * (facts, symbols, types, function keys), as other records hold the numbers (`compiler.driver.CompilerSession.outgrown`). Not
	 * for a session that can return to a published state holding the modules.
	 */
	public function forgetRemovedModules(previous:SessionState):Void {
		var gone:Map<String, Bool> = [], units:Map<String, IrSymbol> = [], any = false;
		for (name => removed in previous.removedModules) {
			if (modules.exists(name))
				continue;
			any = true;
			var canonical = previous.canonicalOf(name), declared = canonical == null ? [] : declaredTypes(canonical);
			declarationFacts.forgetModule(name, declared);
			sessionScope.moduleGraphFacts.forget(inputs.moduleId(name));
			for (type in declared)
				gone.set(type, true);
			for (unitName => unit in removed.units.all) {
				var fn = unit.ir;
				if (fn != null)
					units.set(unitName, fn.symbol);
			}
		}
		if (!any)
			return;
		for (name => module in modules) {
			var canonical = canonicalOf(name);
			if (canonical != null)
				for (type in declaredTypes(canonical))
					gone.remove(type);
			for (unit in module.units.all.keys())
				units.remove(unit);
		}
		for (type in gone.keys()) {
			types.forget(type);
			loweringFacts.forget(type);
			irObjects.forget(IrSymbol.of(type).id);
		}
		var backendCaches = sessionScope.backendCaches;
		for (symbol in units) {
			var key = symbol.functionKey();
			sessionScope.unitIrFacts.forget(key);
			sessionScope.demandEdges.forget(key);
			if (backendCaches != null)
				backendCaches.forgetUnit(key);
			// A kind's sweep looks for memos no build uses only once the kind gained a key, which a deletion gives none.
			irGeneration.forget(symbol.id);
			staticReferences.forget(symbol.id);
		}
	}

	/** The names of the types `canonical` declares. */
	static function declaredTypes(canonical:CanonicalModule):Array<String> {
		var names = [for (decl in canonical.classes) decl.name];
		for (decl in canonical.interfaces)
			names.push(decl.name);
		for (decl in canonical.enums)
			names.push(decl.name);
		for (decl in canonical.abstracts)
			names.push(decl.name);
		for (decl in canonical.aliases)
			names.push(decl.name);
		return names;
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
		var result = new SessionState(new TypeRegistry(), new GenericSpecializationRegistry(), backend.forCandidate(),
			null, backendRegistry);
		for (name => state in modules) {
			var fresh = new ModuleState(name, state.source);
			fresh.packageCode = state.packageCode;
			result.modules.set(name, fresh);
		}
		return result;
	}

	/** The module `name`, copied first when it is still the one `rollback` holds, so a build never writes a module it shares. */
	public function writableState(name:String, rollback:Map<String, ModuleState>):ModuleState {
		var state = modules.get(name);
		if (state == null)
			throw new InternalError('missing module "$name"');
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
		var state = modules.get(entryModule);
		if (state == null)
			throw new InternalError('missing entry module "$entryModule"');
		var outline = state.outline;
		if (state.ast == null && outline != null)
			return outline.entryPoint;
		return compiler.modules.ModuleOutline.entryPointOf(entryModule, state.parsedAst());
	}

	/**
	 * Where a missing entry point is reported: at the entry module's type named as the module, as Haxe reports `-main Main` at
	 * class Main, else at the module's first declaration, else at the start of its file.
	 */
	public function executableEntrySpan(entryModule:String):Null<SourceSpan> {
		// An analysis without an entry requires none, so has no missing entry point to report.
		if (entryModule == compiler.modules.ModuleReachability.NO_ENTRY)
			return null;
		var state = modules.get(entryModule);
		if (state == null)
			throw new InternalError('missing entry module "$entryModule"');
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
}

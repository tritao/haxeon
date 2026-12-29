package compiler.ir.reuse;

import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrFunction;
import compiler.ir.analysis.IrEdges;
import compiler.ir.passes.cleanup.IrWholeProgramNullFold.IrNullFoldBuild;
import compiler.ir.pipeline.IrFunctionPass.IrStageRequest;
import compiler.ir.reuse.IrWalkMemo.IrMethodDependency;
import compiler.ir.reuse.IrWalkMemo.IrProviderDependency;
import compiler.query.NarrowColumn;
import compiler.query.WrittenQueryKind;

/**
 * The reuse state of the IR stages in a session (docs/design/QUERY_ENGINE.md, the stage driver): what each per-function stage
 * made of each function, as kinds of the session's query database (`IrStageQueries`), and the facts their rewrites read
 * (`IrStageFacts`), with the answers verification's facts were worked out from (`IrVerifyAnswers`); the inliner's memo
 * (`IrInlineQueries`); the whole-program walks and steps (`IrWalkMemo`) and summaries
 * (`IrContributionSummary`); and, until they move onto the database too, the contribution memos. The copies of the session state
 * share it: a memo holds only while what it was made from is the same object and what it read has not changed, so what a
 * rolled-back build left is never wrongly reused.
 */
class IrStageMemos {
	/** The session's database, and its kind of the functions the assembly starts from (`SessionState.irGeneration`). */
	public final database:compiler.query.QueryDatabase;

	public final inputs:compiler.query.ComputedQueryKind<IrFunction>;

	/** The facts the per-function stages and the inliner read, a kind of `database`. */
	public final stageFacts:IrStageFacts;

	/** `--check-reuse` in the build under way: what a memo reuses is computed again and compared. */
	public var checks(default, null) = false;

	/** The build the stages run for, counted by `startBuild`. */
	public var build(default, null) = 0;

	/**
	 * How many functions the stages made this build rather than took from a memo (`IrFunctionStages.run` and `derived`): what a
	 * warm build redoes of the per-function stages, which an edit should keep to what it changed.
	 */
	public var rewrites(default, null) = 0;

	/** What each stage of the build looked at (`IrStageVisits`), a new one each build. */
	public var visits(default, null) = new IrStageVisits();

	/** Counts a function a stage made this build (`rewrites`). */
	public inline function rewrote():Void
		rewrites++;

	final queries:SymbolMap<IrStageQueries> = new SymbolMap();

	/** The inliner's memo (`IrInlineQueries`). */
	final inlineQueries:compiler.ir.passes.IrInliner.IrInlineQueries;

	/** The answers verification's facts were worked out from (`IrVerifyStage`). */
	public final verifyAnswers:compiler.ir.IrVerifyStage.IrVerifyAnswers;

	/** The stages' helpers made of their name alone (`IrNamedHelpers`): enum boxes, views and unboxes, split fields', stubs. */
	public final namedHelpers:IrNamedHelpers;

	/** The whole-program walks and steps (`IrMemoDeclarations.steps`), by name. */
	final walks:SymbolMap<IrWalkMemo<Dynamic, Dynamic>> = new SymbolMap();

	/** The contribution summaries the steps declare (`IrSummaryKey`), by name. */
	final summaries:SymbolMap<IrContributionSummary<Dynamic>> = new SymbolMap();

	/**
	 * The kinds of the contributions the steps declare (`IrContributionKey`), by name: all registered when the session starts, so a
	 * store loaded before a step runs finds the kind of what it holds.
	 */
	final contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase> = new SymbolMap();

	/**
	 * The slot and summary of each function of the stage run under way (`IrFunctionStages.run`), their storage kept from one run to
	 * the next; `columnsTaken` while a run holds them, so one inside it, or after a build that failed in one, makes its own.
	 */
	public final runSlots:Array<Int> = [];

	public final runSummaries:Array<Int> = [];

	/**
	 * The two arrays the runs of a stage list write their output into in turn, instead of a copy of the program's functions per
	 * stage: a run whose input is the chain's functions (`runChain`) writes the one its input is not.
	 */
	public final runOutputsA:Array<IrFunction> = [];

	public final runOutputsB:Array<IrFunction> = [];

	/**
	 * The functions the stage list under way holds as its program's (`chainRuns`), then the output a run on them gave: the only
	 * input whose run may write a buffer. A run on any other array, such as a stage's selection of the program's functions, copies:
	 * the buffer it would write may be the program's functions, which the stage still holds.
	 */
	public var runChain:Null<Array<IrFunction>> = null;

	/**
	 * When the stage list's current `functions` array is a stage's cached output (borrowed read-only across consecutive
	 * per-function stages to avoid `copyFrom`), points to that array so any non-pass stage or list exit detaches a copy first.
	 */
	public var borrowedBaseline:Null<Array<IrFunction>> = null;

	/** Changes produced at the end of `IrPipeline.assembly` for `IrPipeline.target` to continue when given the same program. */
	public var assemblyChanges:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges> = null;

	public var assemblyChangesProgram:Null<compiler.ir.Ir.IrProgram> = null;

	/** End-to-end `ProgramChange` produced at the end of `IrPipeline.target` for the backend to consume directly. */
	public var finalChanges:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges> = null;

	public var finalChangesProgram:Null<compiler.ir.Ir.IrProgram> = null;

	/** Last build's final declaration table snapshots for O(N_tables) `ProgramChange.tablesUnchanged` detection. */
	public var prevFinalObjects:Null<Array<compiler.ir.Ir.IrObject>> = null;
	public var prevFinalEnums:Null<Array<compiler.ir.Ir.IrEnum>> = null;
	public var prevFinalInterfaces:Null<Array<compiler.ir.Ir.IrInterface>> = null;
	public var prevFinalStatics:Null<Array<compiler.ir.Ir.IrStaticField>> = null;
	public var prevFinalNatives:Null<Array<compiler.ir.Ir.IrNative>> = null;
	public var prevFinalCNatives:Null<Array<compiler.ir.Ir.IrCNative>> = null;
	public var prevFinalClassIds:Null<Map<String, Int>> = null;

	public var columnsTaken = false;

	/** The number of the last stage run in this session (`IrFunctionPass.prepareRun`), each run's unique. */
	var runsGiven = 0;

	/** A number for a stage run, never given before in this session. */
	public inline function nextRun():Int
		return ++runsGiven;

	/**
	 * Called by a stage list before each stage with its program's functions, the one holder of a run's output in the list: what a run
	 * on them gives the next stage may be a buffer. Any other array a stage passes to a run is not the chain's.
	 */
	public inline function chainRuns(functions:Array<IrFunction>):Void
		runChain = functions;

	/** Detaches a borrowed stage baseline into a fresh copy before any stage or caller that may mutate the list in place. */
	public inline function detachBorrowed(functions:Array<IrFunction>):Array<IrFunction> {
		var result = functions;
		if (borrowedBaseline != null && functions == borrowedBaseline) {
			borrowedBaseline = null;
			result = functions.copy();
		}
		return result;
	}

	/** Empties the reusable stage-output buffers at the end of a pipeline run so no `IrFunction` stays reachable. */
	public function releaseRunBuffers():Void {
		runChain = null;
		borrowedBaseline = null;
		runOutputsA.truncate(0);
		runOutputsB.truncate(0);
	}

	/** The forms the stages kept in their own kinds in this build (`kept`), which `pack` holds packed once it ends. */
	var madeToPack:Array<IrFunction> = [];

	/** Versions already queued in `madeToPack` this build so each function is packed at most once. */
	var packQueued:Null<haxe.ds.IntMap<Bool>> = null;

	/** The functions held packed that the build's thread holds decoded for a stage (`unpack`), which `pack` lets go again. */
	final unpacked:Array<IrFunction> = [];

	/** The functions the build's stages ended with, where every build reads them all (`ended`), until `pack`. */
	var endedWith:Array<IrFunction> = [];

	/**
	 * Notes the functions the build's stages ended with, for a session whose backend reads every one of them in each build
	 * (`BackendSession.readsEveryFunction`): the forms among them stay decoded. Not noted, they are packed like any other form, as
	 * a backend that keeps what it made of each function reads the few it lowers again, decoding each.
	 */
	public function ended(functions:Array<IrFunction>):Void
		endedWith = functions;

	/**
	 * Notes that `stage` kept `kept` for the function it was given, `input`: a form a stage made of a function is packed at the
	 * end.
	 */
	public inline function kept(stage:IrStageQueries, input:IrFunction, kept:IrFunction):Void
		if (kept != input)
			packFunction(kept);

	/** Notes that a stage without an `IrStageQueries` (such as the inliner) kept `kept` in place of `input`, to pack at build end. */
	public inline function keptFunction(input:IrFunction, kept:IrFunction):Void
		if (kept != input)
			packFunction(kept);

	/** Queues `fn` for between-build body packing when it currently holds a decoded body and is not already queued. */
	public inline function packFunction(fn:IrFunction):Void {
		if (fn.bodyDecoded()) {
			var queued = packQueued;
			if (queued == null) {
				queued = new haxe.ds.IntMap<Bool>();
				packQueued = queued;
			}
			if (!queued.exists(fn.version)) {
				queued.set(fn.version, true);
				madeToPack.push(fn);
			}
		}
	}

	/** Takes out of `made` the forms the build ended with (`ended`): only those made as late as the earliest of `made` can be. */
	function leaveEnded(made:Array<IrFunction>):Void {
		if (made.length == 0)
			return;
		var earliest = made[0].version;
		for (fn in made)
			if (fn.version < earliest)
				earliest = fn.version;
		var ending:Null<haxe.ds.ObjectMap<IrFunction, Bool>> = null;
		for (fn in endedWith)
			if (fn.version >= earliest) {
				if (ending == null)
					ending = new haxe.ds.ObjectMap();
				ending.set(fn, true);
			}
		if (ending == null)
			return;
		var kept = 0;
		for (fn in made)
			if (!ending.exists(fn))
				made[kept++] = fn;
		made.truncate(kept);
	}

	/**
	 * What a step's memo missed, `functions`, read on the IR threads, in their order; null where they are too few to (or
	 * `--check-reuse` reads each as it is asked for), and the step reads each as it reaches it. `reader` gives a thread its read,
	 * which may use only its function and what it made of the thread's own. The bodies are decoded here first (`unpack`), and the
	 * caller keeps the results in the memo on its own thread. The build's thread only.
	 */
	public function readMisses<T>(functions:Array<IrFunction>,
			@:escaping reader:() -> ((IrFunction) -> T)):Null<Array<Null<T>>> {
		if (checks || compiler.ir.pipeline.IrColdReads.threads(functions.length) <= 1)
			return null;
		for (fn in functions)
			unpack(fn);
		return compiler.ir.pipeline.IrColdReads.each(functions, reader, (fn, read) -> read(fn));
	}

	/** `fn`'s body decoded for the workers of the stage about to run (`IrFunction.unpack`), until `pack`. The build's thread only. */
	public function unpack(fn:IrFunction):Void
		if (!fn.bodyDecoded()) {
			fn.unpack();
			unpacked.push(fn);
		}

	/**
	 * Holds the forms the build's stages made (`kept`) packed (`IrFunction.holdPacked`), and lets go of the bodies it decoded for a
	 * stage: what the session keeps for the next build, which reads few of them again, decoding each when it does. The forms are
	 * packed on the IR threads, which only read them; the calling thread then holds each, so it is the only thread that changes
	 * how a function holds its body. Called between builds, when no thread reads a function: by the session's host once a build's
	 * requester has its answer (`CompilerSession.betweenBuilds`), else by the next build before it starts.
	 */
	public function pack():Void {
		for (stage in queries)
			stage.pruneDroppedSlots();
		inlineQueries.pruneDropped();
		var made = madeToPack;
		leaveEnded(made);
		endedWith = [];
		var bodies:Array<Null<compiler.ir.IrBody>> = [], keys:Array<Int> = [];
		for (fn in made) {
			bodies.push(fn.bodyToPack());
			keys.push(fn.symbol.functionKey());
		}
		inlineQueries.addToPack(bodies, keys);
		if (bodies.length > 0) {
			var forms = compiler.ir.IrPackedBody.packAll(bodies, keys,
				bodies.length < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS ? 1
				: compiler.ir.pipeline.IrFunctionStages.irThreads());
			for (index in 0...made.length)
				made[index].holdPacked(forms[index]);
			inlineQueries.holdPacked(forms, made.length);
			madeToPack = [];
		}
		for (fn in unpacked)
			fn.holdPacked(null);
		unpacked.truncate(0);
		packQueued = null;
	}

	/**
	 * Has every form the last store segment holds read from it (`IrFunctionTable.evict`), the stages' and the inliner's: what `pack`
	 * packed then leaves the heap. Called between builds, after `pack` and the write.
	 */
	public function evict(segment:haxe.io.Bytes, input:compiler.query.QueryStore.QueryStoreReader):Int
		return table.evict(segment, input,
			evicted -> inlineQueries.forms.eachValue(form -> form.replaceSource(evicted)));

	/** Releases build-local scratch buffers between requests so scratch retains 0 bytes. */
	public function releaseScratch():Void {
		releaseRunBuffers();
		functions.forgetEarlier();
		runSlots.truncate(0);
		runSummaries.truncate(0);
		packQueued = null;
		for (stage in queries)
			stage.narrow();
		for (summary in summaries)
			summary.narrow();
		// The stages and the walks were given nearly the same functions, so their lists hold most pages in common.
		var pages = new IrFunctionList.IrFunctionPagePool();
		stageRuns.kind.eachValue(run -> {
			var slots = run.lastSlots, input = run.lastInput, output = run.lastOutput;
			if (slots != null)
				slots.narrow();
			if (input != null)
				input.share(pages);
			if (output != null)
				output.share(pages);
			run.fitBaseline();
		});
		for (walk in walks)
			walk.shareFunctions(pages);
		inlineQueries.releaseScratch();
	}

	/** Estimated bytes retained by non-database auxiliary table caches (`SessionMemoryReport`). */
	public function auxiliaryTablesBytes():Int {
		var bytes = (prevStartFunctions == null ? 0 : prevStartFunctions.length * 8)
			+ (prevFinalObjects == null ? 0 : prevFinalObjects.length * 8)
			+ (prevFinalEnums == null ? 0 : prevFinalEnums.length * 8)
			+ (prevFinalInterfaces == null ? 0 : prevFinalInterfaces.length * 8)
			+ (prevFinalStatics == null ? 0 : prevFinalStatics.length * 8)
			+ (prevFinalNatives == null ? 0 : prevFinalNatives.length * 8)
			+ (prevFinalCNatives == null ? 0 : prevFinalCNatives.length * 8)
			+ closedTagNames.length * 8
			+ closedChanging.length * 4
			+ typeDescriptors.descriptors.length * 128
			+ staticInitialization.inits.length * 8;
		return bytes;
	}

	/** Estimated scratch bytes retained by `IrStageMemos` outside `QueryDatabase`. */
	public function scratchBytes():Int {
		var bytes = (runSlots.length + runSummaries.length) * 4 + (runOutputsA.length + runOutputsB.length
			+ madeToPack.length + unpacked.length + endedWith.length) * 8;
		var queued = packQueued;
		if (queued != null)
			bytes += 64;
		return bytes + inlineQueries.scratchBytes();
	}

	/**
	 * The program's functions by the number of each name, as the stage under way sees them: the column the stages' views of their
	 * input (`IrFunctionIndex`) and the HashLink backend's view of the final program write, the session's so no build allocates one.
	 */
	public final functions = new compiler.ir.pipeline.IrFunctionIndex.IrFunctionColumn();

	/**
	 * The last static initialization order, kept while what it was worked out from is the same, and the boot functions as a whole
	 * (`StaticInitializationKept`).
	 */
	public final staticInitialization:compiler.ir.pipeline.StaticInitializationOrder.StaticInitializationKept;

	/** The natives a function's calls were last read against (`runtimeNatives`), and their generation. */
	var runtimeNativesKey:Null<String> = null;

	var runtimeNativesGeneration = 0;

	/**
	 * The generation of the program's natives, as `key` lists them (its C natives and the symbols its natives are bound to): the
	 * same while they are, so that what a function's calls need is read again only when they change (`IrRuntimeNeeds.resolve`).
	 */
	public function runtimeNatives(key:String):Int {
		if (key != runtimeNativesKey) {
			runtimeNativesKey = key;
			runtimeNativesGeneration++;
		}
		return runtimeNativesGeneration;
	}

	/** The per-program type-descriptor helpers, contents and boot initializers of the last build (`IrTypeDescriptorsKept`). */
	public final typeDescriptors = new compiler.ir.passes.objects.IrTypeDescriptors.IrTypeDescriptorsKept();

	/** The lowered declaration tables of the last build (`IrDeclarationTablesKept`). */
	public final declarationTables = new compiler.ir.pipeline.IrProgramDeclarations.IrDeclarationTablesKept();

	/** The program indexes' tables of the last build, for this build's indexes over the same declarations (`IrIndexTablesKept`). */
	public final indexTables = new compiler.ir.IrProgramIndex.IrIndexTablesKept();

	/** The functions a query store holds, which the stages' kinds write their values and inputs by (ADR 0025). */
	public final table:compiler.ir.codec.IrFunctionTable;

	/** Each function's edges, which every type-aware walk of the session reads (`edgesOf`). */
	@:allow(compiler.ir.reuse)
	final edgeLists:IrFunctionValues<IrEdges>;

	/**
	 * The session's memos in `database`, every kind registered now, as `declarations` (the pipeline's) and the session's own say, so
	 * that a store loaded before any step runs finds the kind of all it holds.
	 */
	public function new(database:compiler.query.QueryDatabase, inputs:compiler.query.ComputedQueryKind<IrFunction>,
			table:compiler.ir.codec.IrFunctionTable, declarations:IrMemoDeclarations) {
		this.database = database;
		this.inputs = inputs;
		this.table = table;
		staticInitialization = new compiler.ir.pipeline.StaticInitializationOrder.StaticInitializationKept(database,
			inputs);
		stageFacts = database.register(new IrStageFacts(table), Decides);
		namedHelpers = new IrNamedHelpers(database, table, "ir-helpers");
		edgeLists = new IrFunctionValues<IrEdges>(database,
			"ir-edges",
			IrEdges.same, Decides)
			.persistAs(table, new compiler.query.QueryStore.QueryValueCodec<IrEdges>((edges, _,
			output) -> IrEdges.write(edges, table, output),
			(input, _) -> IrEdges.read(table, input)));
		for (key in declarations.contributions)
			contributions.set(SymbolTable.intern(key.name()), key.register(database, table));
		for (key in declarations.steps) {
			var made = key.registerStep(database, table, edgeLists, contributions);
			var keyId = SymbolTable.intern(key.name());
			contributions.set(keyId, made);
			walks.set(keyId, made);
		}
		for (key in declarations.summaries)
			summaries.set(SymbolTable.intern(key.name()), key.register(database, table));
		inlineQueries = new compiler.ir.passes.IrInliner.IrInlineQueries(database, table);
		typeEncodings = database.register(new compiler.query.ComputedQueryKind<String>("ir-type-encodings",
			(left, right) -> left == right), Recomputable);
		for (configuration in declarations.laneConfigurations)
			laneKinds.set(SymbolTable.intern(configuration),
				database.register(new compiler.query.ComputedQueryKind<compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumLanes>("ir-inline-enum-lanes "
				+ configuration, (left, right) -> left == right), Recomputable));
		verifyAnswers = new compiler.ir.IrVerifyStage.IrVerifyAnswers(stageFacts);
		stageRuns = new IrWarmCache<IrStageRunState>(warmCaches, "ir-warm stage-runs");
		livenessPublished = new IrWarmCache<IrLiveness.IrLivenessPublished>(warmCaches, "ir-warm liveness");
		inlineEnumSetup = new IrWarmCache<compiler.ir.passes.enums.IrInlineEnumLowering.IrInlineEnumSetup>(warmCaches,
			"ir-warm inline-enum-setup");
		scalarClosureTables =
			new IrWarmCache<compiler.ir.passes.scalars.IrScalarClosures.IrScalarClosureTables>(warmCaches,
			"ir-warm scalar-closure-tables");
		enumRuntimeSpecCaches = new IrWarmCache<IrEnumRuntimeSpecCache>(warmCaches, "ir-warm enum-runtime-spec");
		valueDynamicDispatchCache = new IrWarmCache<IrValueDynamicDispatchCache>(warmCaches,
			"ir-warm value-dynamic-dispatch");
		nullFoldCache = new IrWarmCache<IrNullFoldBuild>(warmCaches, "ir-warm post-inline null fold");
		overrideBridgesCache = new IrWarmCache<IrOverrideBridgesCache>(warmCaches, "ir-warm override-bridges");
		createdTypes = new IrWarmCache<IrCreatedTypes>(warmCaches, "ir-warm created-types");
		staticNullChecksCache = new IrWarmCache<IrStaticNullChecksCache>(warmCaches, "ir-warm static-null-checks");
		runtimeSurfaceCache = new IrWarmCache<IrRuntimeSurfaceCache>(warmCaches, "ir-warm runtime-surface");
		valueArrayRewriteCache = new IrWarmCache<IrValueArrayRewriteCache>(warmCaches, "ir-warm value-array-rewrite");
		valueConstructorJoinsCache = new IrWarmCache<IrValueConstructorJoinsCache>(warmCaches,
			"ir-warm value-constructor-joins");
		optionalScalarFlowCache = new IrWarmCache<IrOptionalScalarFlowCache>(warmCaches,
			"ir-warm optional-scalar-flow");
		nullableScalarFlowFinishCache = new IrWarmCache<IrNullableScalarFlowFinishCache>(warmCaches,
			"ir-warm nullable-scalar-flow-finish");
		enumTagEscapesCaches = new IrWarmCache<IrTagEscapesCache>(warmCaches, "ir-warm enum-tag-escapes");
		enumTagLoweringCache = new IrWarmCache<IrEnumTagLoweringCache>(warmCaches, "ir-warm enum-tag-lowering");
		interfaceDispatchCache = new IrWarmCache<IrInterfaceDispatchCache>(warmCaches, "ir-warm interface-dispatch");
		genericOwnerErasureCache = new IrWarmCache<IrGenericOwnerErasureCache>(warmCaches,
			"ir-warm generic-owner-erasure");
		entryPruneCache = new IrWarmCache<IrEntryPruneCache>(warmCaches, "ir-warm entry-prune");
		dispatchWalkCache = new IrWarmCache<IrDispatchWalkCache>(warmCaches, "ir-warm dispatch-walk");
		typedDispatchCaches = new IrWarmCache<IrTypedDispatchCache>(warmCaches, "ir-warm typed-dispatch");
		enumDynamicDispatchInputCache = new IrWarmCache<IrEnumDynamicDispatchInputCache>(warmCaches,
			"ir-warm enum-dynamic-dispatch-input");
		enumDynamicDispatchCache = new IrWarmCache<IrEnumDynamicDispatchCache>(warmCaches,
			"ir-warm enum-dynamic-dispatch");
		reflectableCache = new IrWarmCache<IrReflectableCache>(warmCaches, "ir-warm reflectable");
		objectReflectionCache = new IrWarmCache<IrObjectReflectionCache>(warmCaches, "ir-warm object-reflection");
		classIdsCache = new IrWarmCache<IrClassIdsCache>(warmCaches, "ir-warm class-ids");
		fieldHelpersCache = new IrWarmCache<IrFieldHelpersCache>(warmCaches, "ir-warm field-helpers");
		valueDeclarationsCache = new IrWarmCache<IrValueDeclarationsCache>(warmCaches, "ir-warm value-declarations");
		closedEnumTagTableCache = new IrWarmCache<IrClosedEnumTagTableCache>(warmCaches,
			"ir-warm closed-enum-tag-table");
		scalarArgumentsFinishCache = new IrWarmCache<IrScalarArgumentsFinishCache>(warmCaches,
			"ir-warm scalar-arguments-finish");
		stageOverlays = new IrWarmCache<compiler.ir.pipeline.IrFunctionStages.IrStageOverlay>(warmCaches,
			"ir-warm stage-overlays");
		for (name in declarations.stages)
			declareStage(name, false, false);
		for (shared in declarations.sharedStages)
			declareStage(shared.name, shared.settles, true);
		declareStage(SETTLED, true, true);
	}

	/** Last build's settled input function list for skipping unchanged `inputs.put` calls in `startBuild`. */
	var prevStartFunctions:Null<Array<IrFunction>> = null;

	/** The run number `startBuild` named its functions by last build (`IrStageChanges.producer`). */
	var startSent = 0;

	/**
	 * Starts an assembly run on `functions`, its input: each is put into the session's kind of the input functions, which keeps last
	 * build's object for one made again the same, so the stages find the object they made their memos from. `functions` is changed
	 * in place. A stage list's `changes` tell its first stage that they are this start's and, when it compared them with last
	 * build's, which positions changed.
	 */
	public function startBuild(functions:Array<IrFunction>, checks:Bool,
			?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges):Void {
		build++;
		rewrites = 0;
		visits = new IrStageVisits();
		for (_ => walk in walks)
			walk.visits = visits;
		for (_ => summary in summaries)
			summary.visits = visits;
		columnsTaken = false;
		assemblyChanges = null;
		assemblyChangesProgram = null;
		finalChanges = null;
		finalChangesProgram = null;
		releaseRunBuffers();
		this.checks = checks;
		indexTables.startBuild(checks);
		var prev = prevStartFunctions, count = functions.length;
		if (!checks && prev != null && prev.length == count) {
			var dirty:Null<Array<Int>> = null;
			var canPatch = true;
			for (index in 0...count) {
				var fn = functions[index];
				if (fn == prev[index])
					continue;
				if (fn.symbol.id != prev[index].symbol.id || inputs.slotOf(fn.symbol.id) < 0) {
					canPatch = false;
					break;
				}
				if (dirty == null)
					dirty = [];
				dirty.push(index);
			}
			if (canPatch) {
				if (dirty != null)
					for (index in dirty) {
						var fn = functions[index], kept = inputs.put(database, fn.symbol.id, fn);
						if (kept != fn)
							functions[index] = kept;
						else
							packFunction(kept);
						prev[index] = kept;
					}
				var start = nextRun();
				if (changes != null)
					changes.produced(start, startSent, dirty ?? [], count);
				startSent = start;
				return;
			}
		} else if (!checks && prev != null && count > 0) {
			var prevLen = prev.length, maxDiff = count >> 3;
			if (maxDiff < 16)
				maxDiff = 16;
			var lenDiff = count > prevLen ? count - prevLen : prevLen - count;
			if (lenDiff <= maxDiff) {
				var prefixLen = 0, minLen = count < prevLen ? count : prevLen;
				while (prefixLen < minLen && functions[prefixLen].symbol.id == prev[prefixLen].symbol.id)
					prefixLen++;
				var suffixLen = 0, maxSuffix = minLen - prefixLen;
				while (suffixLen < maxSuffix
					&& functions[count - 1 - suffixLen].symbol.id == prev[prevLen - 1 - suffixLen].symbol.id)
					suffixLen++;
				var midCur = count - prefixLen - suffixLen,
					midPrev = prevLen - prefixLen - suffixLen;
				if (midCur <= maxDiff && midPrev <= maxDiff) {
					var prevPos:Array<Int> = [];
					prevPos.resize(count);
					var dirty:Array<Int> = [];
					var canPatch = true;
					for (i in 0...prefixLen) {
						prevPos[i] = i;
						if (functions[i] != prev[i]) {
							if (inputs.slotOf(functions[i].symbol.id) < 0) {
								canPatch = false;
								break;
							}
							dirty.push(i);
						}
					}
					var matchedMid = 0;
					if (canPatch && midCur > 0) {
						var midPrevById = new haxe.ds.IntMap<Int>();
						for (old in prefixLen...prefixLen + midPrev)
							midPrevById.set(prev[old].symbol.id, old);
						for (i in prefixLen...prefixLen + midCur) {
							var fn = functions[i], old = midPrevById.get(fn.symbol.id);
							if (old != null) {
								prevPos[i] = old;
								matchedMid++;
								if (fn != prev[old])
									dirty.push(i);
							} else {
								prevPos[i] = -1;
								dirty.push(i);
							}
						}
					}
					if (canPatch) {
						var shift = prevLen - count;
						for (i in (count - suffixLen)...count) {
							var old = i + shift;
							prevPos[i] = old;
							if (functions[i] != prev[old]) {
								if (inputs.slotOf(functions[i].symbol.id) < 0) {
									canPatch = false;
									break;
								}
								dirty.push(i);
							}
						}
					}
					if (canPatch) {
						for (index in dirty) {
							var fn = functions[index], kept = inputs.put(database, fn.symbol.id, fn);
							if (kept != fn)
								functions[index] = kept;
							else
								packFunction(kept);
						}
						// Hold every live unchanged slot when `inputs` grew or any previous function was removed so sweep drops only dead slots.
						var removedAny = matchedMid < midPrev;
						if (inputs.hasGrown() || removedAny) {
							for (index in 0...count) {
								var slot = inputs.slotOf(functions[index].symbol.id);
								if (slot >= 0)
									inputs.hold(database, slot);
							}
							if (removedAny)
								inputs.markSweepNeeded();
						}
						prevStartFunctions = functions.copy();
						var start = nextRun();
						if (changes != null)
							changes.producedStructural(start, startSent, dirty, prevPos, count);
						startSent = start;
						return;
					}
				}
			}
		}
		// Not compared, the functions are still named, so the next build tells its changes against them.
		startSent = checks ? 0 : nextRun();
		if (changes != null)
			changes.produced(startSent, 0, null, count);
		for (index in 0...count) {
			var fn = functions[index], kept = inputs.put(database, fn.symbol.id, fn);
			if (kept != fn)
				functions[index] = kept;
			else
				packFunction(kept);
		}
		prevStartFunctions = checks ? null : functions.copy();
	}

	/**
	 * The queries of the stage `name`: a memo holds while the stage is given the function it was made from, and what the stage makes
	 * is new, as it was made from another function.
	 */
	public function stage(name:String):IrStageQueries
		return queriesOf(name, false, false);

	/**
	 * The queries of `name`, a kind the stages share for the few functions each derives or adds (`IrStageQueries.sharedKey`); with
	 * `settles`, a function made again the same is the one kept (`IrStageQueries.settles`).
	 */
	public function sharedStage(name:String, settles:Bool):IrStageQueries
		return queriesOf(name, settles, true);

	function declareStage(name:String, settles:Bool, shared:Bool):Void
		queries.set(SymbolTable.intern(name),
			new IrStageQueries(database, name, settles, shared, table, stageRuns, warmSite));

	function queriesOf(name:String, settles:Bool, shared:Bool):IrStageQueries {
		var known = queries.get(SymbolTable.intern(name));
		if (known == null)
			throw new compiler.core.InternalError("the IR stage " + name
				+ " is not declared (IrPipeline.memoDeclarations)");
		if (known.settles != settles || known.shared != shared)
			throw new compiler.core.InternalError("the IR stage kind " + name + " is asked for as another kind");
		return known;
	}

	@:allow(compiler.ir.reuse)
	static function sameObject(left:IrFunction, right:IrFunction):Bool
		return left == right;

	public static function functionName(key:Int):String
		return compiler.ir.IrSymbol.ofFunctionKey(key).name;

	/** What a function's name denotes in this process: its name's number (`IrSymbol.functionKey`). */
	public static final functionKeys =
		new compiler.query.QueryStore.QueryNames(name -> compiler.ir.IrSymbol.of(name)
		.functionKey(), () -> compiler.ir.IrSymbol.functionKeysGiven());

	/** The keys of a kind keyed by its functions' names' numbers, written as the names (`functionKeys`). */
	public static final functionKeyIdentity = compiler.query.QueryStore.QueryKeyIdentity.byNames(functionName,
		functionKeys);

	/** The kind of what the stages without a memo made (`settle`), each stage a part of it: they make few functions. */
	static inline final SETTLED = "ir-settled";

	/**
	 * After `name`, a stage that keeps no memo of its own: each function in `functions` made since `since`
	 * (`IrFunction.versionsGiven`), such as the entry point every build makes, becomes what the stage made of its name last build
	 * when that is the same, so the stages after it find the object they made their memos from, after a restart too. What is kept
	 * is frozen, as the stages after edit copies. `functions` is changed in place, from `from` on: a stage that keeps the places of
	 * the functions before it (`IrStageHooks.placesKept`) made none there.
	 */
	public function settle(name:String, functions:Array<IrFunction>, since:Int,
			builder:Null<compiler.ir.IrBodyBuilder>, from = 0):Void {
		// A stage that made no function has nothing to settle.
		if (IrFunction.versionsGiven() == since)
			return;
		var settled = sharedStage(SETTLED, true);
		visits.add(name + ":settle", functions.length, functions.length - from);
		for (index in from...functions.length) {
			var fn = functions[index];
			if (fn.version > since) {
				var kept = settled.settle(database, name, fn, builder);
				if (kept == fn)
					packFunction(kept);
				functions[index] = kept;
			}
		}
	}

	/** The inliner's memo (`IrInlineQueries`). */
	public inline function inliner():compiler.ir.passes.IrInliner.IrInlineQueries
		return inlineQueries;

	/**
	 * The edges of `fn` the session's type-aware walks follow, kept by the function with the store: read from its body only when
	 * the session has none for it.
	 */
	public function readEdgesAhead(functions:Array<IrFunction>):Void
		edgeLists.readAhead(functions, this, () -> {
			var scratch = IrEdges.scratch();
			fn -> IrEdges.copyOfTypes(fn, scratch);
		});

	/** The edges of `fn` as a walk follows them, kept by the function (`readEdgesAhead` reads many at once). */
	public inline function edgesOf(fn:IrFunction):IrEdges
		return edgeLists.made(fn, fn -> IrEdges.ofTypes(fn));

	/** The summary named `name`, one of the declared (`IrSummaryKey.of`). */
	public function summaryNamed(name:String):IrContributionSummary<Dynamic> {
		var known = summaries.get(SymbolTable.intern(name));
		if (known == null)
			throw new compiler.core.InternalError('contribution summary $name is not declared (IrPipeline.memoDeclarations)');
		return known;
	}

	/** The kind of the contribution named `name`, one of the declared (`IrContributionKey.of`). */
	public function contribution(name:String):compiler.query.QueryKind.QueryKindBase {
		var kind = contributions.get(SymbolTable.intern(name));
		if (kind == null)
			throw new compiler.core.InternalError('contribution $name is not declared (IrPipeline.memoDeclarations)');
		return kind;
	}

	/** What helpers are named by, by the id of the type they are made for (`typeEncoding`), swept with the build. */
	final typeEncodings:compiler.query.ComputedQueryKind<String>;

	/**
	 * What `encode` makes of `type` for the helpers named by it (`IrEnumDynamicDispatch`): kept across builds by the type's id
	 * (`IrTypeIds`), as it is worked out from the type alone.
	 */
	public function typeEncoding(type:compiler.ir.Ir.IrType, encode:(compiler.ir.Ir.IrType) -> String):String {
		var kind = typeEncodings, id = compiler.ir.IrTypeIds.id(type), known = kind.kept(id);
		return kind.put(database, id, known == null ? encode(type) : known);
	}

	/** The lanes of each enum's cases (`IrInlineEnumLayout.lanesOf`), by the configuration they are laid out in. */
	final laneKinds:SymbolMap<compiler.query.ComputedQueryKind<compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumLanes>>
		= new SymbolMap();

	/**
	 * The kind of the lanes `IrInlineEnumLayout` lays out in the configuration `name` (pointer width, target, canonical), by the
	 * id of the enum's type: they are a function of the enums and value objects alone, so a build takes last build's where the
	 * objects they read are the same. Swept with the build.
	 */
	public function inlineEnumLanes(name:String):compiler.query.ComputedQueryKind<compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumLanes> {
		var known = laneKinds.get(SymbolTable.intern(name));
		if (known == null)
			throw new compiler.core.InternalError('the inline enum lanes of $name are not declared (IrPipeline.memoDeclarations)');
		return known;
	}

	/**
	 * The warm caches below, the stage runs' states and the liveness walks published: what a stage run or a whole-program step kept
	 * for the next build to start from, as values of written kinds of `database` (`IrWarmCache` -> `WrittenQueryKind`), registered
	 * after every other kind of the session (`registerWarmCaches`), at key 0 or at the key of a site (`warmSite`). Each names memos
	 * of computed kinds (slots, the functions those made) and says what they hold, so its kind is `namesMemos`: what undoes a write
	 * leaves none, and a rollback that drops memos empties the kind. A build that takes a value to reuse and may change it in place
	 * says so (`IrWarmCache.changeInPlace`). A build not taken so leaves the last taken build's value where it neither wrote nor
	 * took one, and none where it did.
	 */
	final warmCaches:Array<IrWarmCacheBase> = [];

	public final stageRuns:IrWarmCache<IrStageRunState>;
	public final livenessPublished:IrWarmCache<IrLiveness.IrLivenessPublished>;

	/**
	 * The last build's inline enum setup (`IrInlineEnumSetup`): what the lowering reads of the declarations, kept while they and
	 * the eligibility's selection are the same.
	 */
	public final inlineEnumSetup:IrWarmCache<compiler.ir.passes.enums.IrInlineEnumLowering.IrInlineEnumSetup>;

	/** The last build's declarations as the scalar closures map them (`IrScalarClosures.mapTables`). */
	public final scalarClosureTables:IrWarmCache<compiler.ir.passes.scalars.IrScalarClosures.IrScalarClosureTables>;

	/** Cached output of `IrEnumRuntimeSpecializations.materialize`, keyed by mention site. */
	public final enumRuntimeSpecCaches:IrWarmCache<IrEnumRuntimeSpecCache>;

	/** Cached prepared and finished state of `IrValueDynamicDispatch`. */
	public final valueDynamicDispatchCache:IrWarmCache<IrValueDynamicDispatchCache>;

	/** The last build's post-inline null folds: what they read of each function, and each round's answers and folds. */
	public final nullFoldCache:IrWarmCache<IrNullFoldBuild>;

	/** Cached prepared state of `IrOverrideBridges`. */
	public final overrideBridgesCache:IrWarmCache<IrOverrideBridgesCache>;

	/** The types the last build's reached functions let the program create (`IrUninstantiatedTypeNulls`). */
	public final createdTypes:IrWarmCache<IrCreatedTypes>;

	/** Cached reachable set and derived check helpers of `IrStaticNullChecks`. */
	public final staticNullChecksCache:IrWarmCache<IrStaticNullChecksCache>;

	/** Cached runtime surface program outputs of `IrRuntimeSurface.finish`. */
	public final runtimeSurfaceCache:IrWarmCache<IrRuntimeSurfaceCache>;

	/** Cached whole-stage output of `IrValueArrayProgramRewrite.rewriteAll`. */
	public final valueArrayRewriteCache:IrWarmCache<IrValueArrayRewriteCache>;

	/** Cached constructor/accessor expansion tables for `IrValueConstructorJoins`. */
	public final valueConstructorJoinsCache:IrWarmCache<IrValueConstructorJoinsCache>;

	/** Cached callee snapshot sensitivity state of `IrOptionalScalarFlow`. */
	public final optionalScalarFlowCache:IrWarmCache<IrOptionalScalarFlowCache>;

	/** Cached clones of `IrScalarArguments.finishAppended`. */
	public final scalarArgumentsFinishCache:IrWarmCache<IrScalarArgumentsFinishCache>;

	/** Cached specializations and helpers of `IrNullableScalarFlow.finishAppended`. */
	public final nullableScalarFlowFinishCache:IrWarmCache<IrNullableScalarFlowFinishCache>;

	/** Cached adapter lookup tables of `IrTagEscapesPass` / `IrPreInlineFinalize` by stage key. */
	public final enumTagEscapesCaches:IrWarmCache<IrTagEscapesCache>;

	/** Cached prepared state and lowered declarations of `IrEnumTagLoweringPass`. */
	public final enumTagLoweringCache:IrWarmCache<IrEnumTagLoweringCache>;

	/** Cached whole-stage output of `IrInterfaceDispatch.generate`. */
	public final interfaceDispatchCache:IrWarmCache<IrInterfaceDispatchCache>;

	/** Cached whole-stage output of `IrGenericOwnerErasure.generate` + `IrMethodReferences.generate`. */
	public final genericOwnerErasureCache:IrWarmCache<IrGenericOwnerErasureCache>;

	/** The liveness of each function after each walk that publishes it (`IrLiveness`), by the walk's declaration. */
	final livenessByWalk:SymbolMap<IrLiveness> = new SymbolMap();

	/** The liveness the walk declared as `key` publishes (`IrLiveness.declaration`). */
	public function liveness(key:IrKeptKey<IrLiveness.IrLivenessState>):IrLiveness {
		var id = SymbolTable.intern(key.name()), known = livenessByWalk.get(id);
		if (known == null) {
			known = new IrLiveness(this, key);
			livenessByWalk.set(id, known);
		}
		return known;
	}

	/** Cached output of `IrEntryPrune.run`. */
	public final entryPruneCache:IrWarmCache<IrEntryPruneCache>;

	/** Cached unreached set of `IrPipeline.dispatchWalk`. */
	public final dispatchWalkCache:IrWarmCache<IrDispatchWalkCache>;

	/** Cached per-site typed dispatchers (`IrTypedDispatch.generate`). */
	public final typedDispatchCaches:IrWarmCache<IrTypedDispatchCache>;

	/** By site (`warmSite`), what a stage that sets functions in place set last build (`IrStageChanges.overlaid`). */
	public final stageOverlays:IrWarmCache<compiler.ir.pipeline.IrFunctionStages.IrStageOverlay>;

	/**
	 * `changes` after the stage at site `name` set `places` of the functions it was given to `made` and appended the rest from
	 * `start` on (`IrStageChanges.overlaid`); `places` is null when the stage made those functions this build.
	 */
	public function overlaid(name:String, changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges,
			places:Null<Array<Int>>, made:Null<Array<IrFunction>>, start:Int):Void {
		var site = warmSite(name);
		changes.overlaid(stageOverlays.get(site), places, made, start);
		stageOverlays.setAt(site, new compiler.ir.pipeline.IrFunctionStages.IrStageOverlay(changes.producer,
			checks ? null : places, checks ? null : made));
	}

	/** Cached filtered program view of `IrPipeline.enumDynamicDispatchInput`. */
	public final enumDynamicDispatchInputCache:IrWarmCache<IrEnumDynamicDispatchInputCache>;

	/** Cached prepared and finished state of `IrEnumDynamicDispatch`. */
	public final enumDynamicDispatchCache:IrWarmCache<IrEnumDynamicDispatchCache>;

	/** Cached extended reflectable object names (`IrPipeline.reflectableObjects`). */
	public final reflectableCache:IrWarmCache<IrReflectableCache>;

	/** Cached output of `IrObjectReflection.generate`. */
	public final objectReflectionCache:IrWarmCache<IrObjectReflectionCache>;

	/** Cached `IrClassIdState` for `IrPipeline.classIds`. */
	public final classIdsCache:IrWarmCache<IrClassIdsCache>;

	/** Cached split-field helper functions for `IrNullableScalarFlow.fieldHelpers`. */
	public final fieldHelpersCache:IrWarmCache<IrFieldHelpersCache>;

	/** Cached `IrInlineValueLayout.valueDeclarations` fact id keyed by objects array identity. */
	public final valueDeclarationsCache:IrWarmCache<IrValueDeclarationsCache>;

	/** Cached lowered tables of `IrClosedEnumTagAbi`. */
	public final closedEnumTagTableCache:IrWarmCache<IrClosedEnumTagTableCache>;

	/** Cached joined reflectable object names for `IrClosedEnumTagAbi.prepare`. */
	public var lastClosedReflectable:Null<Array<String>> = null;

	public var lastClosedReflectableJoined = "";

	/** Shared type-id -> enum tag names cache for `IrClosedEnumTagAbi.changesId`. */
	public final closedTagNames:Array<Null<Array<String>>> = [];

	/** `closed` map identity that `closedChanging` was computed against. */
	public var closedChangingFor:Null<Map<String, Bool>> = null;

	/** Shared type-id -> changing bit (-1 unknown, 0 no, 1 yes) cache for `IrClosedEnumTagAbi.changesId`. */
	public final closedChanging:Array<Int> = [];

	var warmRegistered = false;

	/** The sites of the warm caches kept by site, each with its key, given the first time it is asked for. */
	final warmSites:SymbolMap<Int> = new SymbolMap();

	/** The key of the warm caches' site `name` (`warmSite`), kept for the session: the sites name no memo. */
	public function warmSite(name:String):Int {
		var id = SymbolTable.intern(name), known = warmSites.get(id);
		if (known != null)
			return known;
		var given = warmSitesGiven++;
		warmSites.set(id, given);
		return given;
	}

	var warmSitesGiven = 0;

	/**
	 * Registers the kinds of the warm caches with `database`: called once the session has registered every other kind, so that the
	 * numbers of the kinds a store keeps stay what they were (`compiler.compilation.SessionScope`).
	 */
	public function registerWarmCaches():Void {
		if (warmRegistered)
			throw new compiler.core.InternalError("the warm caches of the IR stages are registered twice");
		warmRegistered = true;
		for (cache in warmCaches)
			cache.register(database);
	}

	/**
	 * Immediately discards transient stage-memo state left by a failed or rolled-back build (`SessionState.undoUntaken`):
	 * drops queued unpacked outputs, re-packs unpacked inputs, releases run buffers and pass fact sources, prunes rolled-back
	 * stage/inliner slots, and clears non-transactional pass caches so failed builds retain none of their IR writes.
	 */
	public function onRollback():Void {
		madeToPack.truncate(0);
		packQueued = null;
		for (fn in unpacked)
			fn.holdPacked(null);
		unpacked.truncate(0);
		endedWith = [];
		releaseRunBuffers();
		assemblyChanges = null;
		assemblyChangesProgram = null;
		finalChanges = null;
		finalChangesProgram = null;
		prevFinalObjects = null;
		prevFinalEnums = null;
		prevFinalInterfaces = null;
		prevFinalStatics = null;
		prevFinalNatives = null;
		prevFinalCNatives = null;
		prevFinalClassIds = null;
		prevStartFunctions = null;
		startSent = 0;
		stageFacts.clearSources();
		for (stage in queries) {
			stage.pruneDroppedSlots();
			stage.clearFactSnapshot();
		}
		inlineQueries.onRollback();
		compiler.ir.IrBody.releaseEditScratch();
	}

	/** How many unpacked/queued functions remain pending in transient build packing buffers (0 after `pack` or `onRollback`). */
	public function pendingPackCount():Int
		return madeToPack.length + unpacked.length + inlineQueries.pendingPackCount();

	/** Lets go of every memo, for a compile that keeps no session: their values would keep the functions alive. */
	public function clear():Void {
		madeToPack.truncate(0);
		packQueued = null;
		unpacked.truncate(0);
		endedWith = [];
		for (cache in warmCaches)
			cache.clear();
		for (stage in queries)
			stage.clear();
		stageFacts.clearReaders();
		namedHelpers.clear();
		typeEncodings.clear();
		for (lanes in laneKinds)
			lanes.clear();
		inlineQueries.clear();
		verifyAnswers.clear();
		for (walk in walks)
			walk.clear();
		typeDescriptors.clear();
		staticInitialization.clear();
		declarationTables.clear();
		indexTables.clear();
		prevStartFunctions = null;
		startSent = 0;
		assemblyChanges = null;
		assemblyChangesProgram = null;
		finalChanges = null;
		finalChangesProgram = null;
		prevFinalObjects = null;
		prevFinalEnums = null;
		prevFinalInterfaces = null;
		prevFinalStatics = null;
		prevFinalNatives = null;
		prevFinalCNatives = null;
		prevFinalClassIds = null;
		livenessByWalk.clear();
		lastClosedReflectable = null;
		lastClosedReflectableJoined = "";
		closedTagNames.truncate(0);
		closedChangingFor = null;
		closedChanging.truncate(0);
	}
}

/**
 * Type-erased handle for a warm pass cache tracked by `IrStageMemos` (`IrWarmCache<T>`), so `registerWarmCaches()` and `clear()`
 * iterate over one list instead of repeating every warm-cache field by hand.
 */
class IrWarmCacheBase {
	public function new() {}

	public function register(database:compiler.query.QueryDatabase):Void {}

	public function clear():Void {}
}

/**
 * A session warm cache backed by a `WrittenQueryKind<T>` (`namesMemos = true`) on `QueryDatabase`:
 * automatically tracks itself in `IrStageMemos`'s warm-cache list on construction for uniform registration and clearing, and
 * provides `get` / `set` / `setAt` / `changeInPlace` / `active` helpers (plus `value` / `write` aliases).
 */
@:generic
class IrWarmCache<T> extends IrWarmCacheBase {
	public final kind:WrittenQueryKind<T>;

	public function new(registry:Array<IrWarmCacheBase>, name:String) {
		super();
		kind = new WrittenQueryKind<T>(name, true);
		registry.push(this);
	}

	override public function register(database:compiler.query.QueryDatabase):Void
		database.register(kind, Recomputable);

	override public function clear():Void
		kind.clear();

	/** Returns the cached value at `key` (default 0), or null when none is held. */
	public inline function get(key:Int = 0):Null<T>
		return kind.value(key);

	/** Returns the cached value at `key` (default 0) when `checks` is false, or null under `--check-reuse`. */
	public inline function active(checks:Bool, key:Int = 0):Null<T>
		return checks ? null : kind.value(key);

	/** Alias of `get(key)` matching `WrittenQueryKind.value`. */
	public inline function value(key:Int = 0):Null<T>
		return kind.value(key);

	/** Sets the singleton (key 0) value, or removes it (null), in the transaction of the build in progress. */
	public inline function set(value:Null<T>):Void
		kind.write(0, value);

	/** Sets `key`'s value, or removes it (null), in the transaction of the build in progress. */
	public inline function setAt(key:Int, value:Null<T>):Void
		kind.write(key, value);

	/** Alias of `setAt(key, value)` matching `WrittenQueryKind.write`. */
	public inline function write(key:Int, value:Null<T>):Void
		kind.write(key, value);

	/** Marks `key`'s value (default 0) as modified in place during the build in progress. */
	public inline function changeInPlace(key:Int = 0):Void
		kind.changeInPlace(key);
}

/**
 * What one per-function stage made of each function, by its name's number (`IrSymbol.functionKey`, `IrFunctionStages.run`): the
 * memo of the rewrite, a kind of the session's database whose reads are the facts it read (`IrStageFacts`); the version of the
 * function it was made from (`IrFunction.version`), so a memo holds only while the stage is given that same object; the stage's
 * summary of it; and the helpers the rewrite asked for. Like the kind's own, the columns are by the kind's slot of the key
 * (`ComputedQueryKind.slotOf`) and as long as its, and those most stages leave empty (the summaries, the visits, the requests) are
 * empty until a slot has one.
 */
class IrStageQueries {
	public final functions:compiler.query.ComputedQueryKind<IrFunction>;

	/** By slot, the version of the function the memo was made from, `FROM_NAME` for a helper made from its name; 0 for none. */
	var inputs = new NarrowColumn();

	/** By slot, the stage's summary of the function the memo was made from, when it is not 0. */
	var summaries = new NarrowColumn();

	/** By slot, whether the rewrite asked for helpers, which `requests` holds. */
	var asks = new NarrowColumn();

	var requests:Map<Int, Array<IrStageRequest>> = [];

	/** Whether any slot in this stage has a non-zero summary. */
	public var hasSummaries(default, null):Bool = false;

	/** Whether any slot in this stage has recorded helper requests. */
	public var hasRequests(default, null):Bool = false;

	/** Which memos read a fact that changed (`IrFactVisits`). */
	public final visits:IrStageFacts.IrFactVisits<IrFunction>;

	/**
	 * A stage that runs once per part of the program (once per value array element type, `IrValueArrayProgramRewrite`) keys each
	 * function of each part apart, so that one kind holds every part and the count of parts has no limit: by part, the key of each
	 * function by its name's number, plus one (`partKey`); and by key, the name's number. A kind the stages share, of the few
	 * functions each derives or adds (`sharedKey`), keeps a part's keys in a map, not in an array as long as the names.
	 */
	final parts:SymbolMap<NarrowColumn> = new SymbolMap();

	final sharedParts:SymbolMap<Map<Int, Int>> = new SymbolMap();

	/** 1-entry cache for `readKey` on parted stages (`value-array-rewrite`, `value-array-scalar`). */
	var lastPartName:Null<String> = null;

	var lastPartKeys:Null<NarrowColumn> = null;

	final functionsByKey:Array<Int> = [];
	final partNamesByKey:Array<String> = [];

	/**
	 * Whether a function put into the kind again the same is the one kept (`settle`): a kind of what the stages make afresh every
	 * build, where a stage's own kind keeps what it made by the function it was made from. And whether the stages share the kind
	 * (`IrStageMemos.sharedStage`).
	 */
	public final settles:Bool;

	public final shared:Bool;

	/** Whether this stage keys its memos by `(part, function)` rather than by function alone. */
	public final parted:Bool;

	/** What divides a key's part from its function's name, in the name a report gives the key: no function name holds it. */
	static inline final PART_END = "\n";

	/**
	 * The kind of the stage `name` in `database`, persisted (ADR 0025, the step 3 plan's slice 3.3): a key by its function's name
	 * and part, a value by its number in `table`, with what the memo was made from (`made`) beside it: a function by its version,
	 * which the table maps to the function's number (`IrFunctionTable.version`).
	 */
	public function new(database:compiler.query.QueryDatabase, name:String, settles:Bool, shared:Bool,
			table:compiler.ir.codec.IrFunctionTable, runs:IrWarmCache<IrStageRunState>,
			@:escaping siteOf:(String) -> Int) {
		this.settles = settles;
		this.shared = shared;
		this.runs = runs;
		this.siteOf = siteOf;
		runName = name;
		unpartedSite = siteOf(name);
		this.parted = shared || name == compiler.ir.passes.arrays.IrValueArrayProgramRewrite.STAGE
			|| name == compiler.ir.passes.arrays.IrValueArrayScalarLowering.STAGE;
		// Locals, so that naming a key does not read the queries before they are made.
		var byKey = functionsByKey, partNames = partNamesByKey;
		function keyName(key:Int):String
			return byKey.length > 0
				? partNames[key] + PART_END + IrStageMemos.functionName(byKey[key]) : IrStageMemos.functionName(key);
		// A store holds a key as its part and its function's name for parted stages (`readKey`), or directly as
		// `IrStageMemos.functionKeyIdentity` for every unparted stage (no per-key flag).
		function writeKey(key:Int, output:compiler.query.QueryStore.QueryStoreWriter):Void {
			output.flag(byKey.length > 0);
			if (byKey.length == 0) {
				output.writeNamed(IrStageMemos.functionKeys, key, IrStageMemos.functionName);
				return;
			}
			output.text(partNames[key]);
			output.writeNamed(IrStageMemos.functionKeys, byKey[key], IrStageMemos.functionName);
		}
		functions = database.register(new compiler.query.ComputedQueryKind<IrFunction>(name,
			settles ? compiler.ir.codec.IrFunctionStateEquality.same : IrStageMemos.sameObject, null, keyName),
			Recomputable);
		visits = new IrStageFacts.IrFactVisits<IrFunction>(functions);
		functions.persistAs(parted ? new compiler.query.QueryStore.QueryKeyIdentity(writeKey,
			readKey) : IrStageMemos.functionKeyIdentity,
			new compiler.query.QueryStore.QueryValueCodec<IrFunction>((fn, slot, output) -> write(table, fn, slot,
			output),
			(input, slot) -> read(table, input, slot)), table);
	}

	/** The key a store holds as `writeKey` wrote it: its function's name is resolved once per segment (`functionKeys`). */
	function readKey(input:compiler.query.QueryStore.QueryStoreReader):Int {
		if (!input.flag())
			return input.named(IrStageMemos.functionKeys);
		var part = input.text(), named = input.named(IrStageMemos.functionKeys);
		if (shared)
			return sharedKey(part, named);
		var partKeys = part == lastPartName ? lastPartKeys : null;
		if (partKeys == null) {
			partKeys = this.part(part);
			lastPartName = part;
			lastPartKeys = partKeys;
		}
		return partKey(part, partKeys, named);
	}

	/** What a memo was made from, packed with flags for a non-zero summary or helper requests (a pass-through writes two Ints). */
	static inline final INPUT_FUNCTION = 0;

	static inline final INPUT_NAME = 1;
	static inline final INPUT_NONE = 2;
	static inline final INPUT_SAME = 3;
	static inline final HAS_SUMMARY = 4;
	static inline final HAS_ASKED = 8;

	function write(table:compiler.ir.codec.IrFunctionTable, fn:IrFunction, slot:Int,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(table.numberOf(fn));
		var input = slot < inputs.length ? inputs[slot] : 0,
			summary = slot < summaries.length ? summaries[slot] : 0,
			asked = asked(slot);
		var inputTag = (input == fn.version
			&& input > 0) ? INPUT_SAME : input == FROM_NAME ? INPUT_NAME : input == 0 ? INPUT_NONE : INPUT_FUNCTION;
		var flags = inputTag | (summary != 0 ? HAS_SUMMARY : 0) | (asked != null && asked.length > 0 ? HAS_ASKED : 0);
		output.int(flags);
		if (inputTag == INPUT_FUNCTION)
			table.version(input, output);
		if (summary != 0)
			output.int(summary);
		if (asked != null && asked.length > 0) {
			output.int(asked.length);
			for (request in asked) {
				output.int(request.kind);
				output.int(table.typeIndex(request.type));
				var name = request.name;
				output.int(name == null ? 0 : 1);
				if (name != null)
					output.text(name);
			}
		}
	}

	function read(table:compiler.ir.codec.IrFunctionTable, input:compiler.query.QueryStore.QueryStoreReader,
			slot:Int):IrFunction {
		var fn = table.loadedAt(input.int()), flags = input.int(), from = switch (flags & 3) {
			case INPUT_SAME: fn.version;
			case INPUT_NAME: FROM_NAME;
			case INPUT_FUNCTION: table.loadedVersion(input);
			default: 0;
		}, summary = (flags & HAS_SUMMARY) != 0 ? input.int() : 0;
		var asked:Null<Array<IrStageRequest>> = (flags & HAS_ASKED) == 0 ? null : [for (_ in 0...input.int()) {
			var kind = input.int(), type = table.typeAt(input.int()), named = input.int() != 0;
			new IrStageRequest(kind, type, named ? input.text() : null);
		}];
		if (slot >= 0) {
			if (summary == 0 && asked == null && slot < inputs.length && !hasSummaries && !hasRequests)
				inputs[slot] = from;
			else
				made(slot, from, summary, asked);
		}
		return fn;
	}

	/** The keys of the functions of part `name` (`partKey`). */
	public function part(name:String):NarrowColumn {
		if (!parted)
			throw new compiler.core.InternalError('stage "${functions.kindName}" is not marked parted');
		var id = SymbolTable.intern(name), known = parts.get(id);
		if (known == null) {
			known = new NarrowColumn();
			var named = compiler.ir.IrSymbol.functionKeysGiven();
			known.extend(named + (named >> 4));
			parts.set(id, known);
		}
		return known;
	}

	/** The key of the function whose name's number is `named` in the part `name`, whose keys are `keys` (`part`). */
	public inline function partKey(name:String, keys:NarrowColumn, named:Int):Int
		return named < keys.length && keys[named] != 0 ? keys[named] - 1 : givePartKey(name, keys, named);

	function givePartKey(name:String, keys:NarrowColumn, named:Int):Int {
		var key = functionsByKey.length;
		functionsByKey.push(named);
		partNamesByKey.push(name);
		if (named >= keys.length)
			keys.extend(named + 1 + (named >> 1));
		keys[named] = key + 1;
		return key;
	}

	/**
	 * In a kind that settles, `fn`, made by part `name` this build: last build's function of its name there when that is the same,
	 * else `fn`, frozen.
	 */
	public function settle(database:compiler.query.QueryDatabase, name:String, fn:IrFunction,
			builder:Null<compiler.ir.IrBodyBuilder>):IrFunction {
		fn.freeze(builder);
		return functions.put(database, sharedKey(name, fn.symbol.functionKey()), fn);
	}

	/** The key of the function whose name's number is `named` in part `name` of a kind the stages share. */
	public function sharedKey(name:String, named:Int):Int {
		var id = SymbolTable.intern(name), keys = sharedParts.get(id);
		if (keys == null)
			sharedParts.set(id, keys = []);
		var known = keys.get(named);
		if (known != null)
			return known;
		var key = functionsByKey.length;
		functionsByKey.push(named);
		partNamesByKey.push(name);
		keys.set(named, key);
		return key;
	}

	/** Whether `fn` is what the stage's memo holds for its name in the part whose keys are `keys` (`part`), or with no part. */
	public function keeps(keys:Null<NarrowColumn>, fn:IrFunction):Bool {
		var named = fn.symbol.functionKey(), key = keys == null ? named : named < keys.length ? keys[named] - 1 : -1;
		return key >= 0 && functions.kept(key) == fn;
	}

	/** The input of a function made from nothing but its name, such as a helper its name describes (`made`). */
	public static inline final FROM_NAME = -1;

	/** Whether the memo in `slot` was made from the input of version `input`: it holds while nothing it read changed (`current`). */
	public inline function madeFrom(slot:Int, input:Int):Bool
		return slot < inputs.length && inputs[slot] == input && input != 0;

	/**
	 * The stage's summary of `fn`, whose slot is `slot` and whose memo was made from `fn` (`madeFrom`): the one `made` kept. With
	 * `checks` it is compared with `summarize`'s.
	 */
	public inline function keptSummary(slot:Int, fn:IrFunction, pass:compiler.ir.pipeline.IrFunctionPass, checks:Bool,
			stage:String):Int {
		var kept = slot < summaries.length ? summaries[slot] : 0;
		if (checks)
			checkSummary(kept, fn, pass, stage);
		return kept;
	}

	function checkSummary(kept:Int, fn:IrFunction, pass:compiler.ir.pipeline.IrFunctionPass, stage:String):Void
		if (pass.summarize(fn) != kept)
			throw new compiler.core.InternalError('--check-reuse: stage $stage reused the summary of ${fn.name}, which differs from what it summarizes now');

	/** Records that the memo in `slot` was made from the input of version `input`, summarized as `summary`, asking for `asked`. */
	public function made(slot:Int, input:Int, summary:Int, asked:Null<Array<IrStageRequest>>):Void {
		if (slot >= inputs.length)
			inputs.extend(functions.capacity());
		inputs[slot] = input;
		if (summary != 0) {
			hasSummaries = true;
			if (slot >= summaries.length)
				summaries.extend(functions.capacity());
			summaries[slot] = summary;
		} else if (slot < summaries.length)
			summaries[slot] = 0;
		if (asked != null) {
			hasRequests = true;
			if (slot >= asks.length)
				asks.extend(functions.capacity());
			asks[slot] = 1;
			requests.set(slot, asked);
		} else if (slot < asks.length && asks[slot] != 0) {
			asks[slot] = 0;
			requests.remove(slot);
		}
	}

	/** Asks `pass` again for the helpers the memo in `slot` asked for, in order. */
	public inline function replay(slot:Int, pass:compiler.ir.pipeline.IrFunctionPass):Void
		if (slot < asks.length && asks[slot] != 0)
			replayAt(slot, pass);

	function replayAt(slot:Int, pass:compiler.ir.pipeline.IrFunctionPass):Void {
		var asked = requests.get(slot);
		if (asked != null)
			for (request in asked)
				pass.request(request.kind, request.type, request.name);
	}

	/** The helpers the memo in `slot` asked for, or null. */
	public function asked(slot:Int):Null<Array<IrStageRequest>>
		return slot < asks.length && asks[slot] != 0 ? requests.get(slot) : null;

	/**
	 * The states of the stage's runs for `O(changed)` incremental propagation (`IrFunctionStages.run`), one per part and one for an
	 * unparted run, kept by the stage memos (`IrStageMemos.stageRuns`): when the next run receives the same function count and keys
	 * with only a few changed indices and no fact changes, only those indices are visited.
	 */
	final runs:IrWarmCache<IrStageRunState>;

	final siteOf:(String) -> Int;
	final runName:String;
	final unpartedSite:Int;
	final partSites:SymbolMap<Int> = new SymbolMap();

	function runSite(part:Null<String>):Int {
		if (part == null)
			return unpartedSite;
		var id = SymbolTable.intern(part), known = partSites.get(id);
		if (known == null) {
			known = siteOf(runName + PART_END + part);
			partSites.set(id, known);
		}
		return known;
	}

	/**
	 * The state of the run on `part` (null for an unparted run), made when there is none: the run changes it in place
	 * (`WrittenQueryKind.changeInPlace`).
	 */
	public function runState(part:Null<String>):IrStageRunState {
		var site = runSite(part), known = runs.get(site);
		if (known == null) {
			known = new IrStageRunState();
			runs.setAt(site, known);
		} else
			runs.changeInPlace(site);
		return known;
	}

	/** The state the last run on `part` left (null for an unparted run), without taking it; null for none. */
	public function lastRunState(part:Null<String>):Null<IrStageRunState>
		return runs.get(runSite(part));

	var lastFactTables:Null<IrWalkTables> = null;
	var lastFactObjects:Null<Array<compiler.ir.Ir.IrObject>> = null;
	var lastFactInterfaces:Null<Array<compiler.ir.Ir.IrInterface>> = null;
	var lastFactFlag:Bool = false;
	var hasFactFlag:Bool = false;
	var lastFactExtra:Null<Dynamic> = null;
	var lastLayoutPrint:Null<String> = null;

	public function sameTables(program:compiler.ir.Ir.IrProgram):Bool {
		var known = lastFactTables;
		if (known != null && known.holds(program))
			return true;
		lastFactTables = IrWalkTables.of(program);
		return false;
	}

	public function sameObjects(objects:Array<compiler.ir.Ir.IrObject>):Bool {
		var known = lastFactObjects;
		if (known != null && IrWalkTables.sameObjectList(known, objects))
			return true;
		lastFactObjects = objects.copy();
		return false;
	}

	public function sameInterfaces(interfaces:Array<compiler.ir.Ir.IrInterface>):Bool {
		var known = lastFactInterfaces;
		if (known != null && IrWalkTables.sameInterfaceList(known, interfaces))
			return true;
		lastFactInterfaces = interfaces.copy();
		return false;
	}

	public function sameFlag(value:Bool):Bool {
		if (hasFactFlag && lastFactFlag == value)
			return true;
		hasFactFlag = true;
		lastFactFlag = value;
		return false;
	}

	public function sameExtra(value:Dynamic):Bool {
		if (lastFactExtra != null && lastFactExtra == value)
			return true;
		lastFactExtra = value;
		return false;
	}

	/** Returns whether `layoutText` matches the previously observed layout print for this stage. */
	public function sameLayoutPrint(layoutText:String):Bool {
		if (lastLayoutPrint == layoutText)
			return true;
		lastLayoutPrint = layoutText;
		return false;
	}

	public function samePartFact(part:String, value:Int):Bool {
		var state = runState(part);
		if (state.hasPartFact && state.lastPartFact == value)
			return true;
		state.hasPartFact = true;
		state.lastPartFact = value;
		return false;
	}

	public function samePartFunctions(part:String, functions:Array<IrFunction>):Bool {
		var state = runState(part), known = state.lastPartFunctions;
		if (known != null && known.length == functions.length) {
			var allSame = true;
			for (i in 0...known.length)
				if (known[i] != functions[i]) {
					allSame = false;
					break;
				}
			if (allSame)
				return true;
		}
		state.lastPartFunctions = functions.copy();
		return false;
	}

	/** Holds the columns in as few bytes as their values fit, between builds. */
	public function narrow():Void {
		inputs.narrowTo(IrFunction.versionsGiven());
		summaries.narrow();
		asks.narrow();
		visits.narrow();
		for (keys in parts)
			keys.narrow();
	}

	/** Clears slot metadata (`inputs`, `summaries`, `asks`, `requests`) for slots dropped by `sweep()` or rollback. */
	public function pruneDroppedSlots():Void {
		var limit = inputs.length;
		if (limit == 0)
			return;
		var cap = functions.capacity();
		if (limit > cap)
			limit = cap;
		for (slot in 0...limit)
			if (functions.verifiedIn(slot) == 0) {
				inputs[slot] = 0;
				if (slot < summaries.length)
					summaries[slot] = 0;
				if (slot < asks.length && asks[slot] != 0) {
					asks[slot] = 0;
					requests.remove(slot);
				}
			}
	}

	/** Clears non-transactional fact snapshots on rollback so a failed build's tables do not stay pinned. */
	public function clearFactSnapshot():Void {
		lastFactTables = null;
		lastFactObjects = null;
		lastFactInterfaces = null;
		lastFactFlag = false;
		hasFactFlag = false;
		lastFactExtra = null;
		lastLayoutPrint = null;
	}

	/** Lets go of every memo (`IrStageMemos.clear`). */
	public function clear():Void {
		functions.clear();
		inputs = new NarrowColumn();
		summaries = new NarrowColumn();
		hasSummaries = false;
		visits.clear();
		asks = new NarrowColumn();
		requests = [];
		hasRequests = false;
		parts.clear();
		sharedParts.clear();
		lastPartName = null;
		lastPartKeys = null;
		functionsByKey.truncate(0);
		lastFactTables = null;
		lastFactObjects = null;
		lastFactInterfaces = null;
		lastFactFlag = false;
		hasFactFlag = false;
		lastFactExtra = null;
		lastLayoutPrint = null;
	}
}

/**
 * The state a stage's run (`IrStageQueries.runState`, unparted or one per `part`) keeps for `IrFunctionStages.run`'s `O(changed)`
 * incremental propagation: a warm cache (`IrStageMemos.stageRuns`), changed in place by each run.
 */
class IrStageRunState {
	/** The run (`IrStageChanges.producer`) whose output the last run's input was; 0 when not known. */
	public var received = 0;

	/** The last run's number when it named its output to the next stage (`IrStageChanges.producer`); else 0. */
	public var sent = 0;

	/** Whether the last run was told what changed before it (`IrStageChanges`), so it compared those positions alone. */
	public var toldChanges = false;

	/** Filled on the first warm lookup and discarded whenever the stage cannot prove stable input names. */
	public var positions:Null<Array<Int>> = null;
	public var lastInput:Null<IrFunctionList> = null;
	public var lastBaseline:Null<Array<IrFunction>> = null;
	public var lastOutput:Null<IrFunctionList> = null;
	public var lastSlots:Null<NarrowColumn> = null;
	public var lastSummaries:Null<Array<Int>> = null;
	public var lastRequestIndices:Null<Array<Int>> = null;
	public var lastRunRevision:Int = 0;

	/** The number of the run whose input `lastInput` holds (`IrStageRun`), or 0. */
	public var lastRun:Int = 0;

	public var hasPartFact:Bool = false;
	public var lastPartFact:Int = 0;
	public var lastPartFunctions:Null<Array<IrFunction>> = null;

	public function new() {}

	/** The entries `lastBaseline` has room for since it was last held between builds (`Arrays.fitted`). */
	var baselineRoom = 0;

	var fitted:Null<Array<IrFunction>> = null;

	public function fitBaseline():Void {
		var held = lastBaseline;
		if (held == null || (held == fitted && held.length <= baselineRoom))
			return;
		baselineRoom = compiler.core.Arrays.roomFor(held.length);
		fitted = compiler.core.Arrays.fitted(held);
		lastBaseline = fitted;
	}

	/** Makes `lastOutput` hold `output`, writing the pages that change. */
	public function holdOutput(output:Array<IrFunction>):Void {
		var held = lastOutput;
		if (held == null)
			lastOutput = IrFunctionList.of(output, lastInput);
		else
			held.assign(output, held);
	}

	public function reset():Void {
		received = 0;
		sent = 0;
		toldChanges = false;
		positions = null;
		lastInput = null;
		lastBaseline = null;
		fitted = null;
		lastOutput = null;
		lastSlots = null;
		lastSummaries = null;
		lastRequestIndices = null;
		lastRunRevision = 0;
		lastRun = 0;
		hasPartFact = false;
		lastPartFact = 0;
		lastPartFunctions = null;
	}
}

/**
 * What a whole-program step reads of each function, as a summary of the session's database (`QuerySummary`): each function, by its
 * name's number, contributes the items it names (the dispatchers it calls, the enums it mentions), each interned to a key by its
 * text, and the step reads the items some function names (`collect`). A function given as the same object as last run keeps its
 * contribution without being read (`QuerySummary.holdsFrom`, by `IrFunction.version`), so a run costs a compare per function and the
 * reading of those that changed. A step that runs at two places in the pipeline has a summary for each, as their functions differ.
 */
class IrContributionSummary<T> {
	final keys:compiler.query.QuerySummary;

	/** The items' keys by text, and the items and their texts by key: a key is never given to another item. */
	final ids:SymbolMap<Int> = new SymbolMap();

	final items:Array<T> = [];
	final texts:Array<String> = [];

	/** The contribution of every function that names nothing, most of them: one array, not one each. */
	final none:Array<Int> = [];

	/**
	 * The functions last collected, by place: each one's key and version, for skipping unchanged runs without rescanning all
	 * contributors. A version names one function object, so the functions themselves are not held: a step that answers from a
	 * cache collects nothing, and would keep every function an edit replaced since.
	 */
	var lastKeys:Null<NarrowColumn> = null;

	var lastVersions = new NarrowColumn();

	/** The stage run (`IrStageRun.number`) whose functions `lastKeys`/`lastVersions` hold, or 0. */
	var lastRun = 0;

	/** Where the build under way notes what is compared here, set by the session (`IrStageMemos.startBuild`). */
	public var visits:Null<IrStageVisits> = null;

	public function new(keys:compiler.query.QuerySummary)
		this.keys = keys;

	/**
	 * Writes the summary to a store with the functions of `table`: a contributor by its function's key, what it was made from as
	 * that function's version, and an item by its text and `codec` (ADR 0025 decision 9).
	 */
	public function persist(table:compiler.ir.codec.IrFunctionTable, codec:IrSummaryItems<T>):Void
		keys.persistAs(IrStageMemos.functionKeyIdentity, (key, output) -> output.text(texts[key]), input -> {
			// A key a store names takes its item when the segment's memos load, after its tables (`awaited`).
			var text = input.text(), known = ids.get(SymbolTable.intern(text));
			if (known != null)
				return known;
			var key = intern(text, cast null);
			awaited.set(key, true);
			return key;
		}, (key, output) -> codec.write(items[key], table, output), (key, input) -> {
			var item = codec.read(table, input, texts[key]);
			if (awaited.remove(key))
				items[key] = item;
		}, (version, output) -> table.version(version, output), input -> table.loadedVersion(input), table);

	/** The keys a store named that this process had not, until their items are read. */
	final awaited:Map<Int, Bool> = [];

	function intern(text:String, item:T):Int {
		var key = items.length;
		items.push(item);
		texts.push(text);
		ids.set(SymbolTable.intern(text), key);
		return key;
	}

	/**
	 * The items some function of `functions` names, each once, in the order of their keys: `read` gives what one function names, in
	 * the order it names them, and `text` an item's identity. With `checks` a kept contribution is read again and compared. The
	 * order is not the program's, so a caller orders what it makes of them itself. With `memos`, the functions whose contribution
	 * is not held are read on the IR threads (`IrStageMemos.readMisses`); `reader` gives a thread its `read`, where `read` itself
	 * uses what only one thread may.
	 */
	public function collect(database:compiler.query.QueryDatabase, functions:Array<IrFunction>,
			@:escaping read:(IrFunction) -> haxe.ds.ReadOnlyArray<T>,
			text:(T) -> String, checks:Bool, what:String,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun, ?memos:IrStageMemos,
			?reader:() -> ((IrFunction) -> haxe.ds.ReadOnlyArray<T>)):Array<T> {
		var summary = keys;
		var prevKeys = lastKeys, prevVersions = lastVersions;
		var count = functions.length, noted = visits;
		var fastChanged = (!checks && prevKeys != null && prevKeys.length == count
			&& run != null && run.since != 0 && run.since == lastRun) ? run.changed : null;
		if (noted != null)
			noted.add(what, count, fastChanged != null ? fastChanged.length : count);
		if (!checks && prevKeys != null && prevKeys.length == count) {
			var dirty:Null<Array<Int>> = null;
			var canPatch = true;
			if (fastChanged != null) {
				for (index in fastChanged) {
					var fn = functions[index];
					if (fn.version == prevVersions[index])
						continue;
					if (fn.symbol.functionKey() != prevKeys[index]) {
						canPatch = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(index);
				}
			} else {
				for (index in 0...count) {
					var fn = functions[index];
					if (fn.version == prevVersions[index])
						continue;
					if (fn.symbol.functionKey() != prevKeys[index]) {
						canPatch = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(index);
				}
			}
			if (canPatch) {
				if (dirty != null) {
					var ahead = readAhead(functions, dirty, memos, reader ?? () -> read);
					for (index in dirty) {
						var fn = functions[index], key = fn.symbol.functionKey();
						if (!summary.hasFrom(key, fn.version))
							summary.updateExisting(database, key, keysOf(ahead.get(index) ?? read(fn), text),
								fn.version);
						prevVersions[index] = fn.version;
					}
				}
				lastRun = run == null ? 0 : run.number;
				return [for (key in summary.keys(database)) items[key]];
			}
		}
		summary.open(database);
		var ahead = readAhead(functions, null, memos, reader ?? () -> read);
		for (index in 0...count) {
			var fn = functions[index], key = fn.symbol.functionKey();
			if (summary.holdsFrom(database, key, fn.version)) {
				if (checks && !sameKeys(summary.contribution(key), keysOf(read(fn), text)))
					throw new compiler.core.InternalError('--check-reuse: the $what reused for ${fn.name} differ from its code');
				continue;
			}
			summary.contribute(database, key, keysOf(ahead.get(index) ?? read(fn), text), fn.version);
		}
		summary.close(database);
		var keysNow = new NarrowColumn(), versions = new NarrowColumn();
		keysNow.reserve(count);
		versions.reserve(count);
		for (fn in functions) {
			keysNow.push(fn.symbol.functionKey());
			versions.push(fn.version);
		}
		lastKeys = keysNow;
		lastVersions = versions;
		lastRun = run == null ? 0 : run.number;
		return [for (key in summary.keys(database)) items[key]];
	}

	/**
	 * What `reader` reads of those of `functions` at `places` (all of them when null) that no contribution is held of, by place,
	 * where they are read ahead (`IrStageMemos.readMisses`).
	 */
	function readAhead(functions:Array<IrFunction>, places:Null<Array<Int>>, memos:Null<IrStageMemos>,
			@:escaping reader:() -> ((IrFunction) -> haxe.ds.ReadOnlyArray<T>)):Map<Int, haxe.ds.ReadOnlyArray<T>> {
		var read:Map<Int, haxe.ds.ReadOnlyArray<T>> = [],
			count = places == null ? functions.length : places.length;
		if (memos == null || count < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS)
			return read;
		var missed:Array<IrFunction> = [], at:Array<Int> = [];
		for (position in 0...count) {
			var index = places == null ? position : places[position], fn = functions[index];
			if (!keys.hasFrom(fn.symbol.functionKey(), fn.version)) {
				missed.push(fn);
				at.push(index);
			}
		}
		var made = memos.readMisses(missed, reader);
		if (made != null)
			for (position in 0...missed.length) {
				var named = made[position];
				if (named != null)
					read.set(at[position], named);
			}
		return read;
	}

	/**
	 * Brings `fn`'s contribution up to date, given that every other function's is and that `fn` gave one last run: what `collect`
	 * does for it, in the time of the one function.
	 */
	public function update(database:compiler.query.QueryDatabase, fn:IrFunction,
			read:(IrFunction) -> haxe.ds.ReadOnlyArray<T>, text:(T) -> String):Void {
		var key = fn.symbol.functionKey();
		if (keys.hasFrom(key, fn.version))
			return;
		keys.updateExisting(database, key, keysOf(read(fn), text), fn.version);
		// The versions by place are the last collection's: one the function goes back to would read as unchanged.
		lastKeys = null;
		lastRun = 0;
	}

	/** Holds what was last collected in as few bytes as it fits, between builds. */
	public function narrow():Void {
		var last = lastKeys, versions = IrFunction.versionsGiven();
		if (last != null)
			last.narrow();
		lastVersions.narrowTo(versions);
		keys.narrowFrom(versions);
	}

	/** The revision at which an item last joined or left those some function names. */
	public function changedAt(database:compiler.query.QueryDatabase):Int
		return keys.changedAt(database, 0);

	/** The keys of the items `fn` named when last collected (`collect`), in the order it named them; read each with `item`. */
	public function namedBy(fn:IrFunction):haxe.ds.ReadOnlyArray<Int> {
		var named = keys.contribution(fn.symbol.functionKey());
		return named == null ? none : named;
	}

	/** The item `key` stands for (`namedBy`). */
	public inline function item(key:Int):T
		return items[key];

	function keysOf(named:haxe.ds.ReadOnlyArray<T>, text:(T) -> String):Array<Int>
		return named.length == 0 ? none : [for (item in named) {
			var identity = text(item), known = ids.get(SymbolTable.intern(identity));
			known != null ? known : intern(identity, item);
		}];

	static function sameKeys(left:Null<haxe.ds.ReadOnlyArray<Int>>, right:Array<Int>):Bool {
		if (left == null || left.length != right.length)
			return false;
		for (index in 0...right.length)
			if (left[index] != right[index])
				return false;
		return true;
	}
}

/**
 * How a summary's items are written to a store and read back (`IrContributionSummary.persist`), each beside its text, which is its
 * identity: types through the segment's identities (`IrFunctionTable.typeIndex`).
 */
class IrSummaryItems<T> {
	public final write:(T, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	public final read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader, String) -> T;

	public function new(@:escaping write:(T, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader,
		String) -> T) {
		this.write = write;
		this.read = read;
	}

	/** Items that are their text. */
	public static function texts():IrSummaryItems<String>
		return new IrSummaryItems<String>((_, _, _) -> {}, (_, _, text) -> text);

	/** Items that are type ids (`IrTypeIds`). */
	public static function typeIds():IrSummaryItems<Int>
		return new IrSummaryItems<Int>((id, table,
			output) -> output.int(table.typeIndex(compiler.ir.IrTypeIds.type(id))),
			(table, input, _) -> compiler.ir.IrTypeIds.id(table.typeAt(input.int())));

	/** Writes type ids (`IrTypeIds`) through the segment's identities. */
	public static function writeTypeIds(ids:Array<Int>, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.count(ids.length);
		for (id in ids)
			output.int(table.typeIndex(compiler.ir.IrTypeIds.type(id)));
	}

	public static function readTypeIds(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):Array<Int>
		return [for (_ in 0...input.count()) compiler.ir.IrTypeIds.id(table.typeAt(input.int()))];

	/** Writes `types` through the segment's identities. */
	public static function writeTypes(types:Array<compiler.ir.Ir.IrType>, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(types.length);
		for (type in types)
			output.int(table.typeIndex(type));
	}

	public static function readTypes(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):Array<compiler.ir.Ir.IrType>
		return [for (_ in 0...input.count()) table.typeAt(input.int())];
}

/** A contribution as `IrStageMemos` registers it, whatever its value's type. */
/**
 * A value a step puts under a function's key in every build that needs it and finds again in the next (`ComputedQueryKind.put`,
 * `kept`), such as a helper with what it was made from, declared once by that step with how it is written to a query store and
 * read back. A value no build put since the last sweep goes with it. The session registers the kind
 * (`IrMemoDeclarations`); the step reaches it through `of`.
 */
@:generic
class IrKeptKey<V> implements IrContributionDeclaration {
	final kindName:String;
	final same:(V, V) -> Bool;
	final write:(V, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	final read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> V;

	public function new(kindName:String, @:escaping same:(V, V) -> Bool,
			@:escaping write:(V, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> V) {
		this.kindName = kindName;
		this.same = same;
		this.write = write;
		this.read = read;
	}

	public function name():String
		return kindName;

	public function register(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):compiler.query.QueryKind.QueryKindBase {
		var write = this.write, read = this.read;
		return database.register(new compiler.query.ComputedQueryKind<V>(kindName, same, null,
			key -> compiler.ir.IrSymbol.ofFunctionKey(key).name), Decides)
			.persistAs(IrStageMemos.functionKeyIdentity,
			new compiler.query.QueryStore.QueryValueCodec<V>((value, _, output) -> write(value, table, output),
			(input, _) -> read(table, input)), table);
	}

	/** The session's kind of these values. */
	public inline function of(memos:IrStageMemos):compiler.query.ComputedQueryKind<V>
		return cast memos.contribution(kindName);
}

interface IrStepDeclaration {
	function name():String;
	function registerStep(database:compiler.query.QueryDatabase, table:compiler.ir.codec.IrFunctionTable,
			edgeLists:IrFunctionValues<IrEdges>,
			contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):IrWalkMemo<Dynamic, Dynamic>;
}

/**
 * How a step's memo is written to a query store and read back (`IrWalkMemo.persistAs`): its summaries and its result, their
 * functions and types through the store's table (ADR 0025 decision 9).
 */
class IrStepCodec<S, R> {
	public final writeSummary:(S, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void;
	public final readSummary:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> S;
	public final writeResult:(R, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	public final readResult:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> R;

	public function new(@:escaping writeSummary:(S, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readSummary:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> S,
			@:escaping writeResult:(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readResult:(compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreReader) -> R) {
		this.writeSummary = writeSummary;
		this.readSummary = readSummary;
		this.writeResult = writeResult;
		this.readResult = readResult;
	}
}

/**
 * How a walk's or step's result is written to a query store and read back (`IrWalkMemo.persistResultAs`), when its per-function
 * summaries already live in a persisted `IrFunctionValues` or the walk reads no summaries (ADR 0025 decision 9).
 */
class IrResultCodec<R> {
	public final writeResult:(R, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	public final readResult:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> R;

	public function new(@:escaping writeResult:(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readResult:(compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreReader) -> R) {
		this.writeResult = writeResult;
		this.readResult = readResult;
	}

	/** Writes a set of names (`Map<String, Bool>`) in sorted order. */
	public static function writeNameSet(names:Map<String, Bool>,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var list = [for (name in names.keys()) name];
		list.sort(Reflect.compare);
		output.int(list.length);
		for (name in list)
			output.text(name);
	}

	/** Reads a set of names written by `writeNameSet`. */
	public static function readNameSet(input:compiler.query.QueryStore.QueryStoreReader):Map<String, Bool> {
		var names:Map<String, Bool> = [];
		for (_ in 0...input.count())
			names.set(input.text(), true);
		return names;
	}

	/** Writes a set of symbol ids as sorted names, matching `writeNameSet`'s wire format. */
	public static function writeSymbolSet(ids:compiler.core.Symbol.SymbolMap<Bool>,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var list = [for (id in ids.keys()) id.name()];
		list.sort(Reflect.compare);
		output.int(list.length);
		for (name in list)
			output.text(name);
	}

	/** Reads a set of symbol ids written by `writeSymbolSet`. */
	public static function readSymbolSet(input:compiler.query.QueryStore.QueryStoreReader):compiler.core.Symbol.SymbolMap<Bool> {
		var ids = new compiler.core.Symbol.SymbolMap<Bool>();
		for (_ in 0...input.count())
			ids.set(compiler.core.Symbol.SymbolTable.intern(input.text()), true);
		return ids;
	}

	/** A codec for a set of names (`Map<String, Bool>`). */
	public static function nameSet():IrResultCodec<Map<String, Bool>>
		return new IrResultCodec<Map<String, Bool>>((names, _, output) -> writeNameSet(names, output),
			(_, input) -> readNameSet(input));

	/** A codec for a set of symbols (`SymbolMap<Bool>`), written as `nameSet` writes its names. */
	public static function symbolSet():IrResultCodec<compiler.core.Symbol.SymbolMap<Bool>>
		return new IrResultCodec<compiler.core.Symbol.SymbolMap<Bool>>((ids, _, output) -> writeSymbolSet(ids, output),
			(_, input) -> readSymbolSet(input));

	/** A codec for a list of function keys (`IrSymbol.functionKey`), translated by function name (`functionKeys`). */
	public static function functionKeyList():IrResultCodec<Array<Int>>
		return new IrResultCodec<Array<Int>>((values, _, output) -> {
			output.int(values.length);
			for (key in values)
				output.writeNamed(IrStageMemos.functionKeys, key, IrStageMemos.functionName);
		}, (_, input) -> [for (_ in 0...input.count()) input.named(IrStageMemos.functionKeys)]);

	/** A codec for a map between function keys (`IrSymbol.functionKey`), written sorted by key name for deterministic digests. */
	public static function functionKeyMap():IrResultCodec<Map<Int, Int>>
		return new IrResultCodec<Map<Int, Int>>((values, _, output) -> {
			var entries = [for (key => target in values) {
				name: IrStageMemos.functionName(key),
				key: key,
				target: target
			}];
			entries.sort((left, right) -> Reflect.compare(left.name, right.name));
			output.int(entries.length);
			for (entry in entries) {
				output.writeNamed(IrStageMemos.functionKeys, entry.key, IrStageMemos.functionName);
				output.writeNamed(IrStageMemos.functionKeys, entry.target, IrStageMemos.functionName);
			}
		}, (_, input) -> {
			var result:Map<Int, Int> = [];
			for (_ in 0...input.count()) {
				var key = input.named(IrStageMemos.functionKeys),
					target = input.named(IrStageMemos.functionKeys);
				result.set(key, target);
			}
			result;
		});
}

/**
 * A whole-program step, declared once by the step that runs it: its kind's name, when two summaries of a function read the same,
 * and, for a step whose memo is kept with the store, how it is written (`IrStepCodec`, or `withValues` when its summaries already
 * live in a persisted `IrContributionKey`). The session registers every step (`IrMemoDeclarations`); the step reads its memo
 * through `of`.
 */
typedef IrSummaryLookup<S> = IrFunction -> Null<S>;

class IrStepKey<S, R> implements IrStepDeclaration {
	final kindName:String;
	final same:(S, S) -> Bool;
	final codec:Null<IrStepCodec<S, R>>;
	final lookupFactory:Null<(SymbolMap<compiler.query.QueryKind.QueryKindBase>) -> IrSummaryLookup<S>>;
	final resultCodec:Null<IrResultCodec<R>>;

	/** The summaries that give the step nothing (`IrWalkMemo.inertWhen`), or null. */
	final inert:Null<(S) -> Bool>;
	final providers:IrProviderDependency;
	final methods:IrMethodDependency;
	final inertMethod:Null<(compiler.ir.Ir.IrProgram, compiler.ir.Ir.IrObject, IrFunction) -> Bool>;

	public function new(kindName:String, @:escaping same:(S, S) -> Bool, ?codec:IrStepCodec<S, R>,
			?lookupFactory:(SymbolMap<compiler.query.QueryKind.QueryKindBase>) -> IrSummaryLookup<S>,
			?resultCodec:IrResultCodec<R>, ?inert:(S) -> Bool, providers:IrProviderDependency = ReadsProviders,
			methods:IrMethodDependency = ReadsMethods,
			@:escaping ?inertMethod:(compiler.ir.Ir.IrProgram, compiler.ir.Ir.IrObject, IrFunction) -> Bool) {
		this.kindName = kindName;
		this.same = same;
		this.codec = codec;
		this.lookupFactory = lookupFactory;
		this.resultCodec = resultCodec;
		this.inert = inert;
		this.providers = providers;
		this.methods = methods;
		this.inertMethod = inertMethod;
	}

	/**
	 * A step whose per-function summaries are already persisted under `values`, persisting only its memo and result; `inert`, when
	 * given, tells the summaries that give it nothing (`IrWalkMemo.inertWhen`).
	 */
	public static function withValues<S, R>(kindName:String, @:escaping same:(S, S) -> Bool,
			values:IrContributionLookup, resultCodec:IrResultCodec<R>, ?inert:(S) -> Bool,
			providers:IrProviderDependency = ReadsProviders, methods:IrMethodDependency = ReadsMethods,
			@:escaping ?inertMethod:(compiler.ir.Ir.IrProgram, compiler.ir.Ir.IrObject,
		IrFunction) -> Bool):IrStepKey<S, R>
		return new IrStepKey<S, R>(kindName, same, null,
			contributions -> cast values.lookupIn(contributions), resultCodec, inert, providers, methods,
			inertMethod);

	public function name():String
		return kindName;

	public function registerStep(database:compiler.query.QueryDatabase, table:compiler.ir.codec.IrFunctionTable,
			edgeLists:IrFunctionValues<IrEdges>,
			contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):IrWalkMemo<Dynamic, Dynamic> {
		var made = database.register(new IrWalkMemo<S, R>(kindName, same), Decides),
			stored = codec,
			res = resultCodec,
			quiet = inert;
		if (quiet != null)
			made.inertWhen(quiet, providers, methods, inertMethod);
		if (stored != null)
			made.persistAs(table, stored.writeSummary, stored.readSummary, stored.writeResult, stored.readResult);
		else if (res != null) {
			var factory = lookupFactory,
				lookup:Null<(IrFunction) -> Null<S>> = factory == null ? null : factory(contributions);
			made.persistResultAs(table, lookup, res.writeResult, res.readResult);
		}
		return cast made;
	}

	/** The session's memo of this step. */
	public inline function of(memos:IrStageMemos):IrWalkMemo<S, R>
		return cast memos.contribution(kindName);
}

/**
 * A whole-program walk that follows each function's edges (`IrEdges`) or signatures alone, declared once by the step that
 * runs it. Persisted through `IrWalkMemo.persistResultAs` using the session's persisted `edgeLists` (ADR 0025 decision 9).
 */
class IrWalkKey<R> implements IrStepDeclaration {
	final kindName:String;
	final resultCodec:IrResultCodec<R>;
	final usesEdges:Bool;
	final inert:Null<(IrEdges) -> Bool>;

	public function new(kindName:String, resultCodec:IrResultCodec<R>, usesEdges:Bool = true,
			?inert:(IrEdges) -> Bool) {
		this.kindName = kindName;
		this.resultCodec = resultCodec;
		this.usesEdges = usesEdges;
		this.inert = inert;
	}

	public function name():String
		return kindName;

	public function registerStep(database:compiler.query.QueryDatabase, table:compiler.ir.codec.IrFunctionTable,
			edgeLists:IrFunctionValues<IrEdges>,
			contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):IrWalkMemo<Dynamic, Dynamic> {
		var made =
			database.register(new IrWalkMemo<IrEdges, R>(kindName,
			IrEdges.same), Decides),
			quiet = inert;
		if (quiet != null)
			made.inertWhen(quiet);
		made.persistResultAs(table, usesEdges ? edgeLists.of : null, resultCodec.writeResult,
			resultCodec.readResult);
		return cast made;
	}

	/** The session's memo of this walk. */
	public inline function of(memos:IrStageMemos):IrWalkMemo<IrEdges, R>
		return cast memos.contribution(kindName);
}

interface IrContributionDeclaration {
	function name():String;
	function register(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):compiler.query.QueryKind.QueryKindBase;
}

/**
 * What a whole-program step reads of each function alone, declared once by that step: its kind's name, when two values of one
 * function read the same (`--check-reuse`), and how a value is written to a query store and read back, its functions and types
 * through the store's table (ADR 0025 decision 9). The session registers the kind (`IrMemoDeclarations`); the step
 * reads its values through `of`.
 */
interface IrContributionLookup {
	function lookupIn(contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):Dynamic;
}

@:generic
class IrContributionKey<T> implements IrContributionDeclaration implements IrContributionLookup {
	final kindName:String;
	final same:(T, T) -> Bool;
	final write:(T, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	final read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> T;

	public function new(kindName:String, @:escaping same:(T, T) -> Bool,
			@:escaping write:(T, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> T) {
		this.kindName = kindName;
		this.same = same;
		this.write = write;
		this.read = read;
	}

	public function name():String
		return kindName;

	public function register(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):compiler.query.QueryKind.QueryKindBase {
		var write = this.write, read = this.read;
		return new IrFunctionValues<T>(database, kindName, same)
			.persistAs(table,
			new compiler.query.QueryStore.QueryValueCodec<T>((value, _, output) -> write(value, table, output),
			(input, _) -> read(table, input)));
	}

	/** The session's values of this contribution. */
	public inline function of(memos:IrStageMemos):IrFunctionValues<T>
		return cast memos.contribution(kindName);

	/** Returns the lazy per-function lookup (`IrFunctionValues.of`) for this contribution. */
	public function lookupIn(contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):Dynamic {
		var raw = contributions.get(SymbolTable.intern(kindName));
		if (raw == null)
			throw new compiler.core.InternalError('Unregistered contribution "$kindName"');
		var values:IrFunctionValues<T> = cast raw;
		return values.of;
	}
}

typedef IrEnumRuntimeSpecCache = {
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final mentions:Array<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final result:Array<compiler.ir.Ir.IrEnum>;
}

typedef IrTagEscapesCache = {
	var preparedRun:Int;
	final eligibleNames:Array<String>;
	final functionsIn:Array<IrFunction>;
	final boxNames:SymbolMap<String>;
	final unboxNames:SymbolMap<String>;
	final adapterEnums:SymbolMap<String>;
	final tags:Bool;
}

typedef IrEnumTagLoweringCache = {
	var preparedRun:Int;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final functionsIn:Array<IrFunction>;
	final summariesIn:Array<Int>;
	final names:SymbolMap<Bool>;
	final dynamicUnboxes:SymbolMap<compiler.ir.Ir.IrType>;
	final tagEqualities:SymbolMap<Bool>;
	final equalityIndices:Array<Int>;
	final nativeWrappers:SymbolMap<String>;
	final generated:Array<IrFunction>;
	final generatedByName:SymbolMap<IrFunction>;
	final rewrittenGenerated:Array<IrFunction>;
	final wrapperRequired:Array<String>;
	final objectsOut:Array<compiler.ir.Ir.IrObject>;
	final staticsOut:Array<compiler.ir.Ir.IrStaticField>;
	final interfacesOut:Array<compiler.ir.Ir.IrInterface>;
	final enumsOut:Array<compiler.ir.Ir.IrEnum>;
	final boxNames:SymbolMap<String>;
	final unboxNames:SymbolMap<String>;
	final adapterEnums:SymbolMap<String>;
	final tags:Bool;
	final changing:Array<Int>;
	var finishKeptEqualities:Null<SymbolMap<Bool>>;
	var finishEqualityNames:Null<SymbolMap<Bool>>;
	var finishRequiredNames:Null<Array<String>>;
	var finishBaselineIn:Null<Array<IrFunction>>;

	/** The stage run whose `finish` last updated `finishBaselineIn` (`IrStageRun.number`); 0 when none. */
	var finishedRun:Int;
	var finishResultOut:Null<Array<IrFunction>>;
	var finishOutIndexOfIn:Null<Array<Int>>;
	var finishAdapterSlots:Null<Array<Int>>;
	var finishHasNative:Bool;
	var finishNativesOut:Null<Array<compiler.ir.Ir.IrNative>>;
}

typedef IrInterfaceDispatchCache = {
	/** The producer (`IrStageChanges.producer`) of the functions `functionsIn` holds, kept up to date by each reuse; 0 when none. */
	var received:Int;
	final asked:Array<String>;
	final objects:Array<compiler.ir.Ir.IrObject>;
	final interfaces:Array<compiler.ir.Ir.IrInterface>;
	final classIds:Map<String, Int>;
	final ofProgram:Bool;
	final foreignObjects:Bool;
	final spliced:Bool;
	final functionsIn:Array<IrFunction>;
	final madeEntries:Array<IrFunction>;
	final positions:Array<Int>;
	final planSlots:Array<Int>;
	final derivedSlots:Array<Int>;
}

typedef IrGenericOwnerErasureCache = {
	final facts:compiler.ir.pipeline.ProgramFacts;
	final objects:Array<compiler.ir.Ir.IrObject>;
	var functionsIn:Array<IrFunction>;
	final generated:Array<IrFunction>;
	final derivedSlots:Array<Int>;
}

typedef IrEntryPruneCache = {
	var receivedRun:Int;
	var sentRun:Int;
	final declaredMethods:Bool;

	/** The walk last pruned by, and the revision of the liveness it published (`IrLiveness.changedIn`). */
	var walked:compiler.ir.analysis.IrTypeAwareWalk.IrWalkResult;

	var liveness:Int;
	final roots:Array<String>;
	final initializers:Array<String>;
	final initializerSet:SymbolMap<Bool>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	var functionsIn:Array<IrFunction>;
	var keptOutIndex:Array<Int>;
	final functionsOut:Array<IrFunction>;
	final objectsOut:Array<compiler.ir.Ir.IrObject>;
	final stubSlots:Array<Int>;
	final initDerivedSlots:Array<Int>;
	final result:compiler.ir.analysis.IrEntryPrune.IrPruneResult;
}

typedef IrDispatchWalkCache = {
	/** The walk the unreached set was made from, and the revision of the liveness it published (`IrLiveness.changedIn`). */
	var walked:compiler.ir.analysis.IrTypeAwareWalk.IrWalkResult;

	var liveness:Int;

	/** The keys (`IrSymbol.functionKey`) of the functions the set was made for, in their order: the cache holds none of them. */
	var keys:Array<Int>;

	var unreached:Map<String, Bool>;
}

typedef IrTypedDispatchPlacement = {
	final index:Int;
	final fn:IrFunction;
}

typedef IrTypedDispatchCache = {
	/** The producer (`IrStageChanges.producer`) of the functions `functionsIn` holds, kept up to date by each reuse; 0 when none. */
	var received:Int;
	final requests:Array<compiler.ir.passes.objects.IrTypedDispatch.IrTypedDispatchRequest>;
	final objects:Array<compiler.ir.Ir.IrObject>;
	final interfaces:Array<compiler.ir.Ir.IrInterface>;
	final createdClasses:Null<Map<String, Bool>>;
	final interfaceBoxes:Null<Map<String, Bool>>;
	final functionsIn:Array<IrFunction>;
	final sensitiveNames:SymbolMap<Bool>;
	final placements:Array<IrTypedDispatchPlacement>;
	final derivedSlots:Array<Int>;
}

typedef IrEnumDynamicDispatchInputCache = {

	/** The revision of the dispatch walk's liveness the filtered functions were made from (`IrLiveness.changedIn`). */
	var liveness:Int;
	final pruneFromEntry:Bool;
	final entryPoint:Null<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final reachedNatives:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	var functionsIn:Array<IrFunction>;
	var reachedPosOfIndex:Array<Int>;
	var functionsOut:Array<IrFunction>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final cNativesOut:Array<compiler.ir.Ir.IrCNative>;
}

typedef IrEnumDynamicDispatchCache = {
	var preparedRun:Int;
	var unreached:Null<Map<String, Bool>>;
	final hasReflection:Bool;
	final usedReflection:Bool;
	final reflectable:Null<Array<String>>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final reachedNatives:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	var functionsIn:Array<IrFunction>;
	var summariesIn:Array<Int>;
	final sensitiveNames:SymbolMap<Bool>;
	final requests:SymbolMap<compiler.ir.Ir.IrType>;
	final requestedIds:Array<String>;
	final equalities:SymbolMap<String>;
	final reflectiveEqualities:SymbolMap<String>;
	final boxNames:SymbolMap<String>;
	final viewNames:SymbolMap<String>;
	final unboxNames:SymbolMap<String>;
	final taken:SymbolMap<Bool>;
	final needsEqual:Bool;
	final needsReflect:Bool;
	final dropped:SymbolMap<Bool>;
	final encodings:SymbolMap<String>;
	final made:Array<IrFunction>;
	var finishBaselineIn:Null<Array<IrFunction>>;
	var finishedRun:Int;
	/** What `finish` returned last build, its own copy: never the array the stages after it were given. */
	var finishTemplate:Null<Array<IrFunction>>;
	var finishOutIndexOfIn:Null<Array<Int>>;
	var finishUnboxNames:Null<Array<String>>;
	var finishTestNames:Null<Array<String>>;
	var finishDerivedSlots:Null<Array<Int>>;
	var finishNamedKeys:Null<Array<Int>>;
}

typedef IrReflectableCache = {
	final reflectableIn:Array<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final result:Array<String>;
}

typedef IrObjectReflectionCache = {
	final facts:compiler.ir.pipeline.ProgramFacts;
	final observableBitsPrint:String;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final reflectableIn:Array<String>;
	/** The target the helpers were made for (`TargetProfile.key`). */
	final profile:String;

	/** The class ids the dispatchers searched (`IrObjectReflection.generate`), or null when they tested each layout. */
	final classIds:Null<compiler.ir.Ir.IrClassIdState>;
	final reachedIn:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	final functionsIn:Array<IrFunction>;
	final sensitiveMethodNames:SymbolMap<Bool>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final generated:Array<IrFunction>;
	final derivedSlots:Array<Int>;
}

typedef IrClassIdsCache = {
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final retainsObjects:Bool;
	final walk:Null<compiler.ir.analysis.IrTypeAwareWalk.IrWalkResult>;
	final interfaceBoxes:Map<String, Bool>;
	final state:compiler.ir.Ir.IrClassIdState;
}

typedef IrFieldHelpersCache = {
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final helpers:Array<IrFunction>;
	final helperSlots:Array<Int>;
}

typedef IrValueDeclarationsCache = {
	final objects:Array<compiler.ir.Ir.IrObject>;
	final factId:Int;
}

typedef IrClosedEnumTagTableCache = {
	final closed:Array<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final objectsOut:Array<compiler.ir.Ir.IrObject>;
	final interfacesOut:Array<compiler.ir.Ir.IrInterface>;
	final enumsOut:Array<compiler.ir.Ir.IrEnum>;
	final staticsOut:Array<compiler.ir.Ir.IrStaticField>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final cNativesOut:Array<compiler.ir.Ir.IrCNative>;
}

typedef IrValueDynamicDispatchCache = {
	var preparedRun:Int;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	var unreached:Null<Map<String, Bool>>;
	final createdClasses:Null<Map<String, Bool>>;
	final reachedNatives:Null<SymbolMap<Bool>>;
	var functionsIn:Array<IrFunction>;
	var summariesIn:Array<Int>;
	var escapeSigs:Null<haxe.ds.IntMap<Array<Int>>>;
	final requested:Array<compiler.ir.passes.values.IrValueDynamicDispatch.IrValueDynamicRequest>;
	final needsEqual:Bool;
	var hasEqualOut:Bool;
	var generatedEqual:Null<IrFunction>;
	var derivedSlot:Int;
}

typedef IrOverrideBridgesCache = {
	var preparedRun:Int;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	var functionsIn:Array<IrFunction>;
	final methodNames:SymbolMap<Bool>;
	final byName:compiler.ir.IrObjectTable;
	final bridges:Array<IrFunction>;
	final objectsOut:Array<compiler.ir.Ir.IrObject>;
	final rewrittenByName:compiler.ir.IrObjectTable;
}

/** The types a build's reached functions let the program create, with what that was worked out from (`IrUninstantiatedTypeNulls`). */
typedef IrCreatedTypes = {
	/** The last stage run whose functions, by name and place, are the ones this was worked out from (`IrStageRun.number`). */
	var run:Int;

	final reached:Null<SymbolMap<Bool>>;
	final objects:Map<String, compiler.ir.Ir.IrObject>;
	final interfaces:Map<String, compiler.ir.Ir.IrInterface>;

	/** When what the functions create last changed (`IrContributionSummary.changedAt`). */
	final changedAt:Int;

	final types:Map<String, Bool>;

	/** Whether a function creates types by reflection, which creates every one. */
	final all:Bool;
}

typedef IrStaticNullChecksCache = {
	var preparedRun:Int;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final functionsIn:Array<IrFunction>;
	final summariesIn:Array<Int>;
	final consulted:SymbolMap<Bool>;
	final usedByMethodFallback:Bool;
	final reached:SymbolMap<Bool>;
	var finishHelperKeys:Null<Array<String>>;
	var finishMadeHelpers:Null<Array<IrFunction>>;
	var finishDerivedSlots:Null<Array<Int>>;
}

typedef IrRuntimeSurfaceCache = {
	/** The producer (`IrStageChanges.producer`) of the functions `functionsIn` holds; 0 when none. */
	var received:Int;

	/** The run that named the last output (`IrStageChanges.producer`); 0 when the stage list may have settled it after. */
	var sent:Int;

	/** The stage run number last passed to `IrProgramAssembler.RUNTIME_MENTIONS.collect`. */
	var enumMentionsRun:Int;
	final entryPoint:Null<String>;
	final hasInit:Bool;
	final unreachedBodiesEmpty:Bool;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;

	/** What the needs' walk was given with these natives (`IrRuntimeSurface.NEEDS_STEP`). */
	final givenNatives:Array<String>;
	final functionsIn:Array<IrFunction>;
	final sensitiveEntryNames:SymbolMap<Bool>;
	final cNativeCallerNames:SymbolMap<Bool>;
	final cNativeDerivedSlots:Array<Int>;
	final entryDerivedSlot:Int;
	final enumsOut:Array<compiler.ir.Ir.IrEnum>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final functionsOut:Array<IrFunction>;
}

typedef IrValueArrayCachedElement = {
	final element:compiler.ir.Ir.IrType;
	final slotNamespace:Int;
	final expandAll:Bool;
	final hasOptional:Bool;
	final tagUnboxes:SymbolMap<compiler.ir.Ir.IrType>;
	final dynamicCasts:SymbolMap<Bool>;
	final generated:Array<IrFunction>;
}

typedef IrValueArrayRewriteCache = {
	/** The producer (`IrStageChanges.producer`) of the functions `functionsIn` holds; 0 when none. */
	var received:Int;

	/** The run that named the last output (`IrStageChanges.producer`); 0 when none. */
	var sent:Int;

	/** The synthetic run number passed to `IrArrayFactory.lower` after element rewrites, or 0. */
	var beforeFactorySent:Int;
	final pointerBits:Int;
	final target:compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final functionsIn:Array<IrFunction>;
	final sensitiveNames:SymbolMap<Bool>;
	final originNames:SymbolMap<Bool>;
	final adapterNames:SymbolMap<Bool>;
	final trackedValues:SymbolMap<Bool>;
	final trackedInlineEnums:SymbolMap<Bool>;
	final cachedElements:Array<IrValueArrayCachedElement>;
	final objectTable:Null<compiler.ir.IrObjectTable>;
	final existingFunctions:SymbolMap<Bool>;
	final existingNatives:SymbolMap<Bool>;
	final hasTypedRuntime:Bool;
	final lanes:compiler.ir.IrVerifier.IrValueArrayLanes;
	final functionsOut:Array<IrFunction>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final staticsOut:Array<compiler.ir.Ir.IrStaticField>;
	final derivedSlots:Array<Int>;
	final namedHelperSlots:Array<Int>;
	final addedSlots:Array<Int>;
	final stageSpaceNames:Array<String>;
}

typedef IrValueConstructorJoinsCache = {
	var preparedRun:Int;
	final scalarizeJoins:Bool;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final functionsIn:Array<IrFunction>;
	final candidateKeys:SymbolMap<Bool>;
	final table:compiler.ir.IrObjectTable;
	final layouts:compiler.ir.passes.values.IrInlineValueLayout;
	final packets:SymbolMap<Bool>;
	final valueObjects:compiler.ir.IrObjectTable;
	final prepared:SymbolMap<compiler.ir.IrBody>;
	final branches:SymbolMap<compiler.ir.IrBody>;
	final accessors:SymbolMap<compiler.ir.IrBody>;
	final forms:SymbolMap<Null<IrFunction>>;
	final phiFact:Int;
}

typedef IrOptionalScalarFlowCache = {
	var preparedRun:Int;
	final declarationsIn:Array<compiler.ir.Ir.IrObject>;
	final functionsIn:Array<IrFunction>;
	final candidates:SymbolMap<Bool>;
}

typedef IrScalarArgumentsFinishCache = {
	/** The choice's candidates and those with a clone made only when asked for, in publication order. */
	final candidates:Array<String>;
	final pinned:Array<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	/** The clones made only when asked for that the rewrites asked for, in the order asked. */
	final asked:Array<String>;
	/** The candidate of each clone published, and its version (`IrFunction.version`). */
	final sources:Array<String>;
	final versions:Array<Int>;
	final appended:Array<IrFunction>;
	final derivedSlots:Array<Int>;
}

typedef IrNullableScalarFlowFinishCache = {
	final results:compiler.ir.passes.nullability.IrNullableScalarFlow.NullableScalarResults;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final candidateNames:Array<String>;
	final candidateVersions:Array<Int>;
	final candidateShapes:Array<Int>;
	final helperNames:Array<String>;
	final helperTypes:Array<compiler.ir.Ir.IrType>;
	final appended:Array<IrFunction>;
	final derivedSlots:Array<Int>;
}

interface IrSummaryDeclaration {
	function name():String;
	function register(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):IrContributionSummary<Dynamic>;
}

/**
 * A contribution summary (`IrContributionSummary`), declared once by the step that reads it: its name and how its items are written
 * to a store (`IrSummaryItems`). A step that runs at two places in the pipeline declares one for each.
 */
class IrSummaryKey<T> implements IrSummaryDeclaration {
	final kindName:String;
	final items:IrSummaryItems<T>;

	public function new(kindName:String, items:IrSummaryItems<T>) {
		this.kindName = kindName;
		this.items = items;
	}

	public function name():String
		return kindName;

	public function register(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):IrContributionSummary<Dynamic> {
		var made = new IrContributionSummary<T>(database.register(new compiler.query.QuerySummary(kindName), Decides));
		made.persist(table, items);
		return cast made;
	}

	/** The session's summary. */
	public inline function of(memos:IrStageMemos):IrContributionSummary<T>
		return cast memos.summaryNamed(kindName);
}

/** A kind the stages share for the functions each derives or adds (`IrStageMemos.sharedStage`). */
typedef IrSharedStage = {
	final name:String;
	final settles:Bool;
}

/**
 * Everything the session's memos hold, as the pipeline that runs the steps declares it (`IrPipeline.memoDeclarations`): the session
 * registers it all when it starts, and a step reads only what is declared.
 */
class IrMemoDeclarations {
	/** What whole-program steps read of each function alone (`IrContributionKey`, `IrKeptKey`). */
	public final contributions:Array<IrContributionDeclaration>;

	/** The whole-program walks and steps (`IrWalkKey`, `IrStepKey`). */
	public final steps:Array<IrStepDeclaration>;

	/** The contribution summaries (`IrSummaryKey`). */
	public final summaries:Array<IrSummaryDeclaration>;

	/** The per-function stages that keep a memo, by name (`IrFunctionStages.run`). */
	public final stages:Array<String>;

	/** The kinds the stages share (`IrStageMemos.sharedStage`). */
	public final sharedStages:Array<IrSharedStage>;

	/** The configurations inline enum lanes are laid out in (`IrInlineEnumLayout.configurations`). */
	public final laneConfigurations:Array<String>;

	public function new(contributions:Array<IrContributionDeclaration>, steps:Array<IrStepDeclaration>,
			summaries:Array<IrSummaryDeclaration>, stages:Array<String>, sharedStages:Array<IrSharedStage>,
			laneConfigurations:Array<String>) {
		this.contributions = contributions;
		this.steps = steps;
		this.summaries = summaries;
		this.stages = stages;
		this.sharedStages = sharedStages;
		this.laneConfigurations = laneConfigurations;
	}
}

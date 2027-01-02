package compiler.ir.reuse;

import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrFunction;
import compiler.ir.analysis.IrEdges;
import compiler.ir.passes.cleanup.IrWholeProgramNullFold.IrNullFoldBuild;
import compiler.ir.reuse.IrWarmCache.IrWarmCacheBase;
import compiler.ir.reuse.IrWarmRecords.IrClassIdsCache;
import compiler.ir.reuse.IrWarmRecords.IrClosedEnumTagTableCache;
import compiler.ir.reuse.IrWarmRecords.IrCreatedTypes;
import compiler.ir.reuse.IrWarmRecords.IrDispatchWalkCache;
import compiler.ir.reuse.IrWarmRecords.IrEntryPruneCache;
import compiler.ir.reuse.IrWarmRecords.IrEnumDynamicDispatchCache;
import compiler.ir.reuse.IrWarmRecords.IrEnumDynamicDispatchInputCache;
import compiler.ir.reuse.IrWarmRecords.IrEnumRuntimeSpecCache;
import compiler.ir.reuse.IrWarmRecords.IrEnumTagLoweringCache;
import compiler.ir.reuse.IrWarmRecords.IrFieldHelpersCache;
import compiler.ir.reuse.IrWarmRecords.IrGenericOwnerErasureCache;
import compiler.ir.reuse.IrWarmRecords.IrInterfaceDispatchCache;
import compiler.ir.reuse.IrWarmRecords.IrNullableScalarFlowFinishCache;
import compiler.ir.reuse.IrWarmRecords.IrObjectReflectionCache;
import compiler.ir.reuse.IrWarmRecords.IrOptionalPlansCache;
import compiler.ir.reuse.IrWarmRecords.IrOptionalScalarFlowCache;
import compiler.ir.reuse.IrWarmRecords.IrOverrideBridgesCache;
import compiler.ir.reuse.IrWarmRecords.IrReflectableCache;
import compiler.ir.reuse.IrWarmRecords.IrRuntimeSurfaceCache;
import compiler.ir.reuse.IrWarmRecords.IrScalarArgumentsFinishCache;
import compiler.ir.reuse.IrWarmRecords.IrScalarArgumentsPrepareCache;
import compiler.ir.reuse.IrWarmRecords.IrStaticNullChecksCache;
import compiler.ir.reuse.IrWarmRecords.IrTagEscapesCache;
import compiler.ir.reuse.IrWarmRecords.IrTypedDispatchCache;
import compiler.ir.reuse.IrWarmRecords.IrValueArrayRewriteCache;
import compiler.ir.reuse.IrWarmRecords.IrValueConstructorJoinsCache;
import compiler.ir.reuse.IrWarmRecords.IrValueDeclarationsCache;
import compiler.ir.reuse.IrWarmRecords.IrValueDynamicDispatchCache;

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
	final inlineQueries:compiler.ir.passes.IrInlineQueries;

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

	/** Last stage's `IrFunctionList` in the pipeline run, so consecutive first-run stages share unchanged 64-entry pages. */
	public var lastStageList:Null<IrFunctionList> = null;

	/** Changes produced at the end of `IrPipeline.assembly` for `IrPipeline.target` to continue when given the same program. */
	public var assemblyChanges:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges> = null;

	public var assemblyChangesProgram:Null<compiler.ir.Ir.IrProgram> = null;

	/** End-to-end `ProgramChange` produced at the end of `IrPipeline.target` for the backend to consume directly. */
	public var finalChanges:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges> = null;

	public var finalChangesProgram:Null<compiler.ir.Ir.IrProgram> = null;

	/** Last build's assembly input declaration table snapshots for O(N_tables) `ProgramChange.tablesUnchanged` detection. */
	public final prevAssemblyTables = new IrTablesSnapshot();

	/** Last build's final declaration table snapshots for O(N_tables) `ProgramChange.tablesUnchanged` detection. */
	public final prevFinalTables = new IrTablesSnapshot();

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
		lastStageList = null;
		runOutputsA.truncate(0);
		runOutputsB.truncate(0);
	}

	/** The forms this build made and the bodies it decoded, which `pack` holds packed once it ends. */
	final packing = new IrStagePacking();

	/** The input functions of the last assembly run, which `startBuild` compares this one's with. */
	final startInputs:IrStageInputs;

	/**
	 * Notes the functions the build's stages ended with, for a session whose backend reads every one of them in each build
	 * (`BackendSession.readsEveryFunction`): the forms among them stay decoded. Not noted, they are packed like any other form, as
	 * a backend that keeps what it made of each function reads the few it lowers again, decoding each.
	 */
	public function ended(functions:Array<IrFunction>):Void
		packing.ended(functions);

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
	public inline function packFunction(fn:IrFunction):Void
		packing.queue(fn);

	/**
	 * What a step's memo missed, `functions`, read on the IR threads, in their order; null where they are too few to (or
	 * `--check-reuse` reads each as it is asked for), and the step reads each as it reaches it. `reader` gives a thread its read,
	 * which may use only its function and what it made of the thread's own. The bodies are decoded here first (`unpack`), and the
	 * caller keeps the results in the memo on its own thread. The build's thread only.
	 *
	 * The read-ahead contract of the session's lazy memos (`IrFunctionValues.readAhead`, `IrContributionSummary`):
	 *
	 * - asking whether a value is held (`IrFunctionValues.has`, `QuerySummary.hasFrom`) decodes no value a store gave lazily and
	 *   does not count as asking for it (`askedIn`, `usedAt`), so it leaves what a sweep drops as it was;
	 * - asking for a value (`IrFunctionValues.of` and `made`) decodes it then;
	 * - a read-ahead is given exactly the functions the loop after it visits, so that no other body is decoded and no value is
	 *   made that nothing asks for: a walk that finds what it visits as it goes reads each step's frontier ahead, not the
	 *   program's functions.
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
	public inline function unpack(fn:IrFunction):Void
		packing.unpack(fn);

	/**
	 * Holds the forms the build's stages made (`kept`) packed, and lets go of the bodies it decoded for a stage
	 * (`IrStagePacking.pack`). Called between builds, when no thread reads a function: by the session's host once a build's
	 * requester has its answer (`CompilerSession.betweenBuilds`), else by the next build before it starts.
	 */
	public function pack():Void {
		for (stage in queries)
			stage.pruneDroppedSlots();
		inlineQueries.pruneDropped();
		packing.pack(inlineQueries);
	}

	/**
	 * Has every form the last store segment holds read from it (`IrFunctionTable.evict`), the stages' and the inliner's: what `pack`
	 * packed then leaves the heap. Called between builds, after `pack` and the write.
	 */
	public function evict(segment:std.bytes.Bytes, input:compiler.query.QueryStore.QueryStoreReader):Int
		return table.evict(segment, input,
			evicted -> inlineQueries.forms.eachValue(form -> form.replaceSource(evicted)));

	/** Pool holding packed per-function IR summaries (`IrNullFoldFacts`, `IrTagEscapeRecord`, `IrCallEdges`) in `ColdArena` at idle. */
	final summaryPool = new compiler.core.ColdIntPool();

	/** Releases build-local scratch buffers between requests so scratch retains 0 bytes. */
	public function releaseScratch():Void {
		releaseRunBuffers();
		functions.forgetEarlier();
		runSlots.truncate(0);
		runSummaries.truncate(0);
		packing.releaseScratch();
		for (stage in queries)
			stage.narrow();
		for (summary in summaries)
			summary.narrow();
		// The stages and the walks were given nearly the same functions, so their lists hold most pages in common.
		var pages = new IrFunctionList.IrFunctionPagePool();
		stageRuns.kind.eachValue(run -> {
			var slots = run.lastSlots,
				input = run.lastInput,
				output = run.lastOutput,
				baseline = run.lastBaseline,
				pos = run.positions,
				reqs = run.lastRequestIndices;
			if (slots != null)
				slots.narrow();
			if (input != null)
				input.share(pages);
			if (output != null)
				output.share(pages);
			if (baseline != null)
				baseline.share(pages);
			if (compiler.core.ColdArena.active() != null)
				run.borrowedArray = null;
			if (pos != null)
				pos.keepCold();
			if (reqs != null)
				reqs.keepCold();
		});
		for (walk in walks)
			walk.shareFunctions(pages);
		inlineQueries.releaseScratch();
		if (compiler.core.ColdArena.active() != null) {
			nullFoldCache.kind.eachValue(build -> {
				for (fact in build.facts)
					fact.packCold(summaryPool);
				for (round in build.rounds)
					for (fact in round.facts)
						fact.packCold(summaryPool);
			});
			for (key in compiler.ir.passes.cleanup.IrWholeProgramNullFold.WALKS) {
				var walk = walks.get(SymbolTable.intern(key.name()));
				if (walk != null)
					walk.eachSummary(s -> (cast s:compiler.ir.passes.cleanup.IrWholeProgramNullFold.IrNullFoldFacts)
						.packCold(summaryPool));
			}
			var escapes = compiler.ir.passes.enums.IrClosedEnumTagAbi.ESCAPES.of(this);
			escapes.eachValue(rec -> rec.packCold(summaryPool));
			var choiceWalk = walks.get(SymbolTable.intern(compiler.ir.passes.enums.IrClosedEnumTagAbi.CHOICE.name()));
			if (choiceWalk != null)
				choiceWalk.eachSummary(s -> (cast s:compiler.ir.passes.enums.IrClosedEnumTagAbi.IrTagEscapeRecord)
					.packCold(summaryPool));
			var callEdges = compiler.ir.passes.IrInliner.CALL_EDGES.of(this);
			callEdges.eachValue(e -> e.packCold(summaryPool));
			var lastInline = inlineQueries.lastRun();
			if (lastInline != null)
				for (e in lastInline.edges)
					if (e != null)
						e.packCold(summaryPool);
			var compWalk = walks.get(SymbolTable.intern(compiler.ir.passes.IrInliner.COMPONENTS.name()));
			if (compWalk != null)
				compWalk.eachSummary(s -> (cast s:compiler.ir.passes.IrInliner.IrCallEdges).packCold(summaryPool));
			summaryPool.keepCold();
		}
	}

	/** Estimated bytes retained by non-database auxiliary table caches (`SessionMemoryReport`). */
	public function auxiliaryTablesBytes():Int {
		var bytes = startInputs.retainedBytes()
			+ prevAssemblyTables.retainedBytes()
			+ prevFinalTables.retainedBytes()
			+ closedTagNames.length * 8
			+ closedChanging.length * 4
			+ typeDescriptors.descriptors.length * 128
			+ staticInitialization.inits.length * 8;
		return bytes;
	}

	/** Estimated scratch bytes retained by `IrStageMemos` outside `QueryDatabase`. */
	public function scratchBytes():Int
		return (runSlots.length + runSummaries.length) * 4 + (runOutputsA.length + runOutputsB.length) * 8
			+ packing.scratchBytes()
			+ inlineQueries.scratchBytes();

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
		inlineQueries = new compiler.ir.passes.IrInlineQueries(database, table);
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
		nullableClosureTables =
			new IrWarmCache<compiler.ir.passes.scalars.IrScalarClosures.IrScalarClosureTables>(warmCaches,
			"ir-warm nullable-closure-tables");
		scalarClosureTables =
			new IrWarmCache<compiler.ir.passes.scalars.IrScalarClosures.IrScalarClosureTables>(warmCaches,
			"ir-warm scalar-closure-tables");
		enumRuntimeSpecCaches = new IrWarmCache<IrEnumRuntimeSpecCache>(warmCaches, "ir-warm enum-runtime-spec");
		valueDynamicDispatchCache = new IrWarmCache<IrValueDynamicDispatchCache>(warmCaches,
			"ir-warm value-dynamic-dispatch");
		nullFoldCache = new IrWarmCache<IrNullFoldBuild>(warmCaches, "ir-warm post-inline null fold");
		intFieldRangesCache =
			new IrWarmCache<compiler.ir.passes.cleanup.IrIntFieldRanges.IrIntFieldRangesCache>(warmCaches,
			"ir-warm post-inline int ranges");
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
		optionalPlansCache = new IrWarmCache<IrOptionalPlansCache>(warmCaches, "ir-warm optional-plans");
		objectReflectionCache = new IrWarmCache<IrObjectReflectionCache>(warmCaches, "ir-warm object-reflection");
		classIdsCache = new IrWarmCache<IrClassIdsCache>(warmCaches, "ir-warm class-ids");
		fieldHelpersCache = new IrWarmCache<IrFieldHelpersCache>(warmCaches, "ir-warm field-helpers");
		valueDeclarationsCache = new IrWarmCache<IrValueDeclarationsCache>(warmCaches, "ir-warm value-declarations");
		closedEnumTagTableCache = new IrWarmCache<IrClosedEnumTagTableCache>(warmCaches,
			"ir-warm closed-enum-tag-table");
		scalarArgumentsPrepareCache = new IrWarmCache<IrScalarArgumentsPrepareCache>(warmCaches,
			"ir-warm scalar-arguments-prepare");
		scalarArgumentsFinishCache = new IrWarmCache<IrScalarArgumentsFinishCache>(warmCaches,
			"ir-warm scalar-arguments-finish");
		stageOverlays = new IrWarmCache<compiler.ir.pipeline.IrFunctionStages.IrStageOverlay>(warmCaches,
			"ir-warm stage-overlays");
		startInputs = new IrStageInputs(this);
		for (name in declarations.stages)
			declareStage(name, false, false);
		for (shared in declarations.sharedStages)
			declareStage(shared.name, shared.settles, true);
		declareStage(SETTLED, true, true);
	}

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
		startInputs.put(functions, checks, changes);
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
	public inline function inliner():compiler.ir.passes.IrInlineQueries
		return inlineQueries;

	/**
	 * The edges of `fn` the session's type-aware walks follow, kept by the function with the store: read from its body only when
	 * the session has none for it.
	 */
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

	/** The last build's declarations as `IrNullableClosureAbi` maps them. */
	public final nullableClosureTables:IrWarmCache<compiler.ir.passes.scalars.IrScalarClosures.IrScalarClosureTables>;

	/** The last build's declarations as the scalar closures map them (`IrScalarClosures.mapTables`). */
	public final scalarClosureTables:IrWarmCache<compiler.ir.passes.scalars.IrScalarClosures.IrScalarClosureTables>;

	/** Cached output of `IrEnumRuntimeSpecializations.materialize`, keyed by mention site. */
	public final enumRuntimeSpecCaches:IrWarmCache<IrEnumRuntimeSpecCache>;

	/** Cached prepared and finished state of `IrValueDynamicDispatch`. */
	public final valueDynamicDispatchCache:IrWarmCache<IrValueDynamicDispatchCache>;

	/** The last build's post-inline null folds: what they read of each function, and each round's answers and folds. */
	public final nullFoldCache:IrWarmCache<IrNullFoldBuild>;

	/** The last build's post-inline int field ranges: schema, solved ranges, per-function flags, and sparse rewritten outputs. */
	public final intFieldRangesCache:IrWarmCache<compiler.ir.passes.cleanup.IrIntFieldRanges.IrIntFieldRangesCache>;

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

	/** Cached prepared candidate lookup tables of `IrScalarArguments.prepare`. */
	public final scalarArgumentsPrepareCache:IrWarmCache<IrScalarArgumentsPrepareCache>;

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

	/** Whether the objects held optional fields to store (`IrOptionalFieldStorage.hasPlans`), and which objects they were. */
	public final optionalPlansCache:IrWarmCache<IrOptionalPlansCache>;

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
		packing.rollBack();
		releaseRunBuffers();
		assemblyChanges = null;
		assemblyChangesProgram = null;
		finalChanges = null;
		finalChangesProgram = null;
		prevAssemblyTables.clear();
		prevFinalTables.clear();
		prevFinalClassIds = null;
		startInputs.forget();
		stageFacts.clearSources();
		for (stage in queries) {
			stage.pruneDroppedSlots(true);
			stage.clearFactSnapshot();
		}
		inlineQueries.onRollback();
		compiler.ir.IrBody.releaseEditScratch();
	}

	/** How many unpacked/queued functions remain pending in transient build packing buffers (0 after `pack` or `onRollback`). */
	public function pendingPackCount():Int
		return packing.pendingCount() + inlineQueries.pendingPackCount();

	/** Lets go of every memo, for a compile that keeps no session: their values would keep the functions alive. */
	public function clear():Void {
		packing.clear();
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
		startInputs.forget();
		assemblyChanges = null;
		assemblyChangesProgram = null;
		finalChanges = null;
		finalChangesProgram = null;
		prevAssemblyTables.clear();
		prevFinalTables.clear();
		prevFinalClassIds = null;
		livenessByWalk.clear();
		lastClosedReflectable = null;
		lastClosedReflectableJoined = "";
		closedTagNames.truncate(0);
		closedChangingFor = null;
		closedChanging.truncate(0);
		summaryPool.clear();
	}
}

package compiler.ir.reuse;

import compiler.ir.model.IrFunction;
import compiler.ir.pipeline.IrFunctionPass.IrStageRequest;

/**
 * The reuse state of the IR stages in a session (docs/design/QUERY_ENGINE.md, the stage driver): what each per-function stage
 * made of each function, as kinds of the session's query database (`IrStageQueries`), and the facts their rewrites read
 * (`IrStageFacts`), with the answers verification's facts were worked out from (`IrVerifyAnswers`); the inliner's memo
 * (`IrInlineQueries`); the whole-program walks and steps (`IrWalkMemo`) and summaries
 * (`IrContributionSummary`); and, until they move onto the database too, the contribution memos. The copies of the session state
 * share it: a memo holds only while what it was made from is the same object and what it read has not changed, so what a
 * rolled-back build left is never wrongly reused.
 */
@:nullSafety(Strict)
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

	/** Counts a function a stage made this build (`rewrites`). */
	public inline function rewrote():Void
		rewrites++;

	final queries:Map<String, IrStageQueries> = [];

	/** The inliner's memo, registered the first time the stage runs (`inliner`). */
	var inlineQueries:Null<compiler.ir.passes.inlining.IrInliner.IrInlineQueries> = null;

	/** The answers verification's facts were worked out from (`IrVerifyStage`). */
	public final verifyAnswers:compiler.ir.verify.IrVerifyStage.IrVerifyAnswers;

	/**
	 * Generated helpers whose name says all they are made of (the enum dispatch's boxes, views and unboxes), by the symbol of the
	 * name: a build that asks for one again takes last build's, without making it. What a build did not keep is swept with it.
	 */
	var helpers:Null<compiler.query.ComputedQueryKind<IrFunction>> = null;

	/** The whole-program walks and steps registered (`walk`, `step`), by name. */
	final walks:Map<String, IrWalkMemo<Dynamic, Dynamic>> = [];

	/** The walks that follow edges (`walk`), which share the summary of a function they are given as the same object. */
	final edgeWalks:Array<IrWalkMemo<compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary, Dynamic>> = [];

	/** The contribution summaries the steps registered (`summary`), by name. */
	final summaries:Map<String, IrContributionSummary<Dynamic>> = [];

	/** The contribution memos the stages registered (`contribution`), by name, each begun with every build. */
	final contributions:Map<String, IrContributionMemo<Dynamic>> = [];

	/**
	 * The slot and summary of each function of the stage run under way (`IrFunctionStages.run`), their storage kept from one run to
	 * the next; `columnsTaken` while a run holds them, so one inside it, or after a build that failed in one, makes its own.
	 */
	public final runSlots:Array<Int> = [];

	public final runSummaries:Array<Int> = [];
	public final runOutputsA:Array<IrFunction> = [];
	public final runOutputsB:Array<IrFunction> = [];
	public var columnsTaken = false;

	/** Empties the reusable stage-output buffers at the end of a pipeline run so no `IrFunction` stays reachable. */
	public function releaseRunBuffers():Void {
		runOutputsA.truncate(0);
		runOutputsB.truncate(0);
	}

	/**
	 * The program's functions by the number of each name, as the stage under way sees them: the column the stages' views of their
	 * input (`IrFunctionIndex`) and the HashLink backend's view of the final program write, the session's so no build allocates one.
	 */
	public final functions = new compiler.ir.pipeline.IrFunctionIndex.IrFunctionColumn();

	/** The last static initialization order, kept while what it was worked out from is the same (`StaticInitializationKept`). */
	public final staticInitialization = new compiler.ir.pipeline.StaticInitializationOrder.StaticInitializationKept();

	/** The per-program type-descriptor helpers, contents and boot initializers of the last build (`IrTypeDescriptorsKept`). */
	public final typeDescriptors = new compiler.ir.passes.objects.IrTypeDescriptors.IrTypeDescriptorsKept();

	/** The interface dispatch entries' plans (`IrInterfaceDispatch.generate`), kept while what each is made of holds. */
	public final interfaceDispatch = new compiler.ir.passes.objects.IrInterfaceDispatch.IrInterfaceDispatchKept();

	/** The type test helpers and the ranges each was made from (`IrClassTypeTests`). */
	public final classTypeTests = new compiler.ir.passes.objects.IrClassTypeTests.IrClassTypeTestsKept();

	/** The functions a query store holds, which the stages' kinds write their values and inputs by (ADR 0025). */
	public final table:compiler.ir.codec.IrFunctionTable;

	/** Each function's walk summary, which every walk of the session reads (`walkSummary`). */
	final walkSummaries:IrFunctionValues<compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary>;

	/** Each function's closures and map stores, which the enum escape reach reads (`IrEnumEscapeReach.storesOf`). */
	public final escapeStores:IrFunctionValues<Array<Array<Int>>>;

	/** What each function needs of the runtime surface, which the assembly reads (`IrRuntimeNeeds`). */
	public final runtimeNeeds:IrFunctionValues<compiler.ir.pipeline.IrProgramAssembler.IrRuntimeNeeds>;

	/** The functions each function takes as closures, which the scalar argument choice reads (`IrScalarArguments`). */
	public final closureNames:IrFunctionValues<haxe.ds.ReadOnlyArray<String>>;

	/** What each function's rows do with closures, which the scalar closure ABI reads (`IrClosureUses`). */
	public final closureUses:IrFunctionValues<compiler.ir.passes.scalars.IrScalarClosures.IrClosureUses>;

	/** What each function calls, which the inliner's call graph reads (`IrCallEdges`). */
	public final callEdges:IrFunctionValues<compiler.ir.passes.inlining.IrInliner.IrCallEdges>;

	/** What each function lets escape, which the closed enum tags read (`IrTagEscapeRecord`). */
	public final tagEscapes:IrFunctionValues<compiler.ir.passes.enums.IrClosedEnumTagAbi.IrTagEscapeRecord>;

	/** Each function's uses of enums, which the inline enum eligibility reads (`IrInlineEnumUses`). */
	public final inlineEnumUses:IrFunctionValues<compiler.ir.passes.enums.IrInlineEnumEligibility.IrInlineEnumUses>;

	public function new(database:compiler.query.QueryDatabase, inputs:compiler.query.ComputedQueryKind<IrFunction>,
			table:compiler.ir.codec.IrFunctionTable) {
		this.database = database;
		this.inputs = inputs;
		this.table = table;
		stageFacts = database.register(new IrStageFacts(table));
		walkSummaries = new IrFunctionValues<compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary>(database,
			"ir-walk-summaries",
			compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary.same)
			.persistAs(table,
			new compiler.query.QueryStore.QueryValueCodec<compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary>((summary,
			_,
			output) -> compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary.write(summary, table, output),
			(input, _) -> compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary.readStored(table, input)));
		escapeStores = new IrFunctionValues<Array<Array<Int>>>(database, "ir-escape-stores",
			compiler.ir.analysis.IrEnumEscapeReach.sameStores)
			.persistAs(table, new compiler.query.QueryStore.QueryValueCodec<Array<Array<Int>>>((lists, _, output) -> {
				IrSummaryItems.writeTypeIds(lists[0], table, output);
				IrSummaryItems.writeTypeIds(lists[1], table, output);
			}, (input, _) -> [IrSummaryItems.readTypeIds(table, input), IrSummaryItems.readTypeIds(table, input)]));
		runtimeNeeds = new IrFunctionValues<compiler.ir.pipeline.IrProgramAssembler.IrRuntimeNeeds>(database,
			"ir-runtime-needs",
			compiler.ir.pipeline.IrProgramAssembler.IrRuntimeNeeds.same)
			.persistAs(table,
			new compiler.query.QueryStore
			.QueryValueCodec<compiler.ir.pipeline.IrProgramAssembler.IrRuntimeNeeds>((needs, _,
			output) -> compiler.ir.pipeline.IrProgramAssembler.IrRuntimeNeeds.write(needs, output),
			(input, _) -> compiler.ir.pipeline.IrProgramAssembler.IrRuntimeNeeds.readStored(input)));
		closureNames = new IrFunctionValues<haxe.ds.ReadOnlyArray<String>>(database, "ir-closure-names",
			compiler.ir.model.Ir.IrObjectTools.sameNames)
			.persistAs(table,
			new compiler.query.QueryStore.QueryValueCodec<haxe.ds.ReadOnlyArray<String>>((names, _, output) -> {
				output.count(names.length);
				for (name in names)
					output.text(name);
			}, (input, _) -> [for (_ in 0...input.count()) input.text()]));
		closureUses = new IrFunctionValues<compiler.ir.passes.scalars.IrScalarClosures.IrClosureUses>(database,
			"ir-closure-uses", compiler.ir.passes.scalars.IrScalarClosures.IrClosureUses.same)
			.persistAs(table,
			new compiler.query.QueryStore
			.QueryValueCodec<compiler.ir.passes.scalars.IrScalarClosures.IrClosureUses>((uses, _,
			output) -> compiler.ir.passes.scalars.IrScalarClosures.IrClosureUses.write(uses, table, output),
			(input, _) -> compiler.ir.passes.scalars.IrScalarClosures.IrClosureUses.readStored(table, input)));
		callEdges = new IrFunctionValues<compiler.ir.passes.inlining.IrInliner.IrCallEdges>(database, "ir-call-edges",
			compiler.ir.passes.inlining.IrInliner.IrCallEdges.same)
			.persistAs(table,
			new compiler.query.QueryStore.QueryValueCodec<compiler.ir.passes.inlining.IrInliner.IrCallEdges>((edges,
			_, output) -> compiler.ir.passes.inlining.IrInliner.IrCallEdges.write(edges, table, output),
			(input, _) -> compiler.ir.passes.inlining.IrInliner.IrCallEdges.readStored(table, input)));
		tagEscapes = new IrFunctionValues<compiler.ir.passes.enums.IrClosedEnumTagAbi.IrTagEscapeRecord>(database,
			"ir-tag-escapes", compiler.ir.passes.enums.IrClosedEnumTagAbi.IrTagEscapeRecord.same)
			.persistAs(table,
			new compiler.query.QueryStore
			.QueryValueCodec<compiler.ir.passes.enums.IrClosedEnumTagAbi.IrTagEscapeRecord>((record,
			_, output) -> compiler.ir.passes.enums.IrClosedEnumTagAbi.IrTagEscapeRecord.write(record, table, output),
			(input, _) -> compiler.ir.passes.enums.IrClosedEnumTagAbi.IrTagEscapeRecord.readStored(table, input)));
		inlineEnumUses =
			new IrFunctionValues<compiler.ir.passes.enums.IrInlineEnumEligibility.IrInlineEnumUses>(database,
			"ir-inline-enum-uses", compiler.ir.passes.enums.IrInlineEnumEligibility.IrInlineEnumUses.same)
			.persistAs(table,
			new compiler.query.QueryStore
			.QueryValueCodec<compiler.ir.passes.enums.IrInlineEnumEligibility.IrInlineEnumUses>((uses,
			_, output) -> compiler.ir.passes.enums.IrInlineEnumEligibility.IrInlineEnumUses.write(uses, table, output),
			(input, _) -> compiler.ir.passes.enums.IrInlineEnumEligibility.IrInlineEnumUses.readStored(table, input)));
		verifyAnswers = new compiler.ir.verify.IrVerifyStage.IrVerifyAnswers(stageFacts);
		// A stage's kind is registered when the stage first runs; a store loaded before that registers the kinds it holds.
		database.makesKinds(IrStageQueries.family(false, false), name -> queriesOf(name, false, false));
		for (settles in [false, true])
			database.makesKinds(IrStageQueries.family(settles, true), name -> queriesOf(name, settles, true));
		database.makesKinds(HELPERS, _ -> helperKind());
		database.makesKinds(SUMMARIES, name -> {
			var _:IrContributionSummary<Dynamic> = summary(name);
		});
		database.makesKinds(compiler.ir.passes.inlining.IrInliner.IrInlineQueries.FAMILY, _ -> inliner());
	}

	/**
	 * Starts an assembly run on `functions`, its input: each is put into the session's kind of the input functions, which keeps last
	 * build's object for one made again the same, so the stages find the object they made their memos from. `functions` is changed
	 * in place.
	 */
	public function startBuild(functions:Array<IrFunction>, checks:Bool):Void {
		build++;
		rewrites = 0;
		columnsTaken = false;
		releaseRunBuffers();
		this.checks = checks;
		for (memo in contributions)
			memo.begin(build);
		for (index in 0...functions.length) {
			var fn = functions[index], kept = inputs.put(database, fn.symbol.id, fn);
			if (kept != fn)
				functions[index] = kept;
		}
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

	function queriesOf(name:String, settles:Bool, shared:Bool):IrStageQueries {
		var known = queries.get(name);
		if (known == null) {
			known = new IrStageQueries(database, name, settles, shared, table);
			queries.set(name, known);
		} else if (known.settles != settles || known.shared != shared)
			throw new compiler.core.InternalError("the IR stage kind " + name + " is asked for as another kind");
		return known;
	}

	@:allow(compiler.ir.reuse)
	static function sameObject(left:IrFunction, right:IrFunction):Bool
		return left == right;

	public static function functionName(key:Int):String
		return compiler.ir.model.IrSymbol.ofFunctionKey(key).name;

	/** What a function's name denotes in this process: its name's number (`IrSymbol.functionKey`). */
	public static final functionKeys =
		new compiler.query.QueryStore.QueryNames(name -> compiler.ir.model.IrSymbol.of(name)
		.functionKey());

	/** The keys of a kind keyed by its functions' names' numbers, written as the names (`functionKeys`). */
	public static final functionKeyIdentity = compiler.query.QueryStore.QueryKeyIdentity.byNames(functionName,
		functionKeys);

	/** The kind of what the stages without a memo made (`settle`), each stage a part of it: they make few functions. */
	static inline final SETTLED = "ir-settled";

	/**
	 * After `name`, a stage that keeps no memo of its own: each function in `functions` made since `since`
	 * (`IrFunction.versionsGiven`), such as the entry point every build makes, becomes what the stage made of its name last build
	 * when that is the same, so the stages after it find the object they made their memos from, after a restart too. What is kept
	 * is frozen, as the stages after edit copies. `functions` is changed in place.
	 */
	public function settle(name:String, functions:Array<IrFunction>, since:Int,
			builder:Null<compiler.ir.model.IrBodyBuilder>):Void {
		// A stage that made no function has nothing to settle.
		if (IrFunction.versionsGiven() == since)
			return;
		var settled = sharedStage(SETTLED, true);
		for (index in 0...functions.length) {
			var fn = functions[index];
			if (fn.version > since)
				functions[index] = settled.settle(database, name, fn, builder);
		}
	}

	/** The inliner's memo (`IrInlineQueries`), registered the first time the stage asks for it. */
	public function inliner():compiler.ir.passes.inlining.IrInliner.IrInlineQueries {
		var known = inlineQueries;
		if (known == null)
			inlineQueries = known = new compiler.ir.passes.inlining.IrInliner.IrInlineQueries(database, table);
		return known;
	}

	/**
	 * The walk summary of `fn` (`IrWalkSummary`) the session's walks read, kept by the function with the store: read from its body
	 * only when the session has none for it.
	 */
	public inline function walkSummary(fn:IrFunction):compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary
		return walkSummaries.made(fn, compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary.read);

	/**
	 * The session's walk `name` (`IrWalkMemo`), which follows edges (`IrWalkSummary`) or reads no summary, registered the first time
	 * a step asks for it.
	 */

	public function walk<R>(name:String):IrWalkMemo<compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary, R> {
		var known = walks.get(name);
		if (known != null)
			return cast known;
		var made = database.register(new IrWalkMemo<compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary, Dynamic>(name,
			compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary.same, edgeWalks));
		edgeWalks.push(made);
		walks.set(name, cast made);
		return cast made;
	}

	/**
	 * The session's whole-program step `name` (`IrWalkMemo`), which reads a summary `S` of each function of its own, compared by
	 * `same`; registered the first time the step asks for it.
	 */
	public function step<S, R>(name:String, @:escaping same:(S, S) -> Bool):IrWalkMemo<S, R> {
		var known = walks.get(name);
		if (known != null)
			return cast known;
		var made = database.register(new IrWalkMemo<S, Dynamic>(name, same, null));
		walks.set(name, cast made);
		return cast made;
	}

	/**
	 * The session's contribution summary `name` (`IrContributionSummary`), registered the first time a step asks for it or a store
	 * loaded holds it, and kept with the store.
	 */
	public function summary<T>(name:String):IrContributionSummary<T> {
		var known = summaries.get(name);
		if (known == null) {
			known = new IrContributionSummary<Dynamic>(database.register(new compiler.query.QuerySummary(name)));
			known.persist(table, summaryItems(name), SUMMARIES);
			summaries.set(name, known);
		}
		return cast known;
	}

	static inline final SUMMARIES = "ir-summaries";

	/**
	 * How the items of summary `name` are stored, by the step it is of (its name before the site): each step's summary is declared
	 * here, so a store loaded before the step runs makes it with its codec.
	 */
	static function summaryItems(name:String):IrSummaryItems<Dynamic> {
		var colon = name.indexOf(":"), step = colon < 0 ? name : name.substr(0, colon);
		return switch step {
			case "enum-mentions", "interface-call-requests": cast IrSummaryItems.texts();
			case "array-types": cast IrSummaryItems.typeIds();
			case "erasure-requests": cast compiler.ir.passes.objects.IrGenericOwnerErasure.summaryItems();
			case "interface-requests": cast compiler.ir.passes.objects.IrTypedDispatch.summaryItems();
			default: throw new compiler.core
				.InternalError('contribution summary $name declares no way to store its items');
		}
	}

	/** The session's memo of `key`, registered the first time a stage asks for it. */
	public function contribution<T>(key:IrContributionKey<T>):IrContributionMemo<T> {
		var memo = contributions.get(key.name);
		if (memo == null) {
			memo = new IrContributionMemo<Dynamic>();
			memo.begin(build);
			contributions.set(key.name, memo);
		}
		return cast memo;
	}

	/** What helpers are named by, by the id of the type they are made for (`typeEncoding`), swept with the build. */
	var typeEncodings:Null<compiler.query.ComputedQueryKind<String>> = null;

	/**
	 * What `encode` makes of `type` for the helpers named by it (`IrEnumDynamicDispatch`): kept across builds by the type's id
	 * (`IrTypeIds`), as it is worked out from the type alone.
	 */
	public function typeEncoding(type:compiler.ir.model.Ir.IrType, encode:compiler.ir.model.Ir.IrType->String):String {
		var kind = typeEncodings;
		if (kind == null)
			typeEncodings = kind = database.register(new compiler.query.ComputedQueryKind<String>("ir-type-encodings",
				(left, right) -> left == right));
		var id = compiler.ir.model.IrTypeIds.id(type), known = kind.kept(id);
		return kind.put(database, id, known == null ? encode(type) : known);
	}

	/** The lanes of each enum's cases (`IrInlineEnumLayout.lanesOf`), by the configuration they are laid out in. */
	final laneKinds:Map<String, compiler.query.ComputedQueryKind<compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumLanes>>
		= [];

	/**
	 * The kind of the lanes `IrInlineEnumLayout` lays out in the configuration `name` (pointer width, target, canonical), by the
	 * id of the enum's type: they are a function of the enums and value objects alone, so a build takes last build's where the
	 * objects they read are the same. Swept with the build.
	 */
	public function inlineEnumLanes(name:String):compiler.query
		.ComputedQueryKind<compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumLanes> {
		var known = laneKinds.get(name);
		if (known == null) {
			known = database.register(new compiler.query
				.ComputedQueryKind<compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumLanes>("ir-inline-enum-lanes "
				+ name, (left, right) -> left == right));
			laneKinds.set(name, known);
		}
		return known;
	}

	/** Last build's helper `name`, or null. */
	public function helper(name:String):Null<IrFunction> {
		var kind = helpers;
		return kind == null ? null : kind.kept(compiler.ir.model.IrSymbol.of(name).functionKey());
	}

	/**
	 * Keeps `fn` for the next build (`helper`), with its body frozen: the next build is handed this object, so no stage of this
	 * one may edit its body in place.
	 */
	public function keepHelper(fn:IrFunction, ?builder:compiler.ir.model.IrBodyBuilder):Void {
		fn.freezeBody(builder);
		helperKind().put(database, fn.symbol.functionKey(), fn);
	}

	/** The name and family of the kind of the helpers (`keepHelper`). */
	static inline final HELPERS = "ir-helpers";

	function helperKind():compiler.query.ComputedQueryKind<IrFunction> {
		var kind = helpers;
		if (kind != null)
			return kind;
		var functions = table;
		// A helper made again is kept as made: whether it is the same is the stage's to settle, not the memo's.
		var made = database.register(new compiler.query.ComputedQueryKind<IrFunction>(HELPERS, sameObject, null,
			functionName)
			.persistAs(functionKeyIdentity,
			new compiler.query.QueryStore.QueryValueCodec<IrFunction>((fn, _,
			output) -> output.int(functions.numberOf(fn)),
			(input, _) -> functions.loadedAt(input.int())), HELPERS));
		helpers = made;
		return made;
	}

	/** Lets go of every memo, for a compile that keeps no session: their values would keep the functions alive. */
	public function clear():Void {
		for (stage in queries)
			stage.clear();
		stageFacts.clearReaders();
		var kind = helpers;
		if (kind != null)
			kind.clear();
		var encodings = typeEncodings;
		if (encodings != null)
			encodings.clear();
		for (lanes in laneKinds)
			lanes.clear();
		var inliner = inlineQueries;
		if (inliner != null)
			inliner.clear();
		verifyAnswers.clear();
		summaries.clear();
		for (walk in walks)
			walk.clear();
		contributions.clear();
		typeDescriptors.clear();
	}
}

/**
 * What one per-function stage made of each function, by its name's number (`IrSymbol.functionKey`, `IrFunctionStages.run`): the
 * memo of the rewrite, a kind of the session's database whose reads are the facts it read (`IrStageFacts`); the version of the
 * function it was made from (`IrFunction.version`), so a memo holds only while the stage is given that same object; the stage's
 * summary of it; and the helpers the rewrite asked for. Like the kind's own, the columns are by the kind's slot of the key
 * (`ComputedQueryKind.slotOf`) and as long as its, and those most stages leave empty (the summaries, the visits, the requests) are
 * empty until a slot has one.
 */
@:nullSafety(Strict)
class IrStageQueries {
	public final functions:compiler.query.ComputedQueryKind<IrFunction>;

	/** By slot, the version of the function the memo was made from, `FROM_NAME` for a helper made from its name; 0 for none. */
	var inputs:Array<Int> = [];

	/** By slot, the stage's summary of the function the memo was made from, when it is not 0. */
	var summaries:Array<Int> = [];

	/** By slot, whether the rewrite asked for helpers, which `requests` holds. */
	var asks:Array<Int> = [];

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
	final parts:Map<String, Array<Int>> = [];

	final sharedParts:Map<String, Map<Int, Int>> = [];

	final functionsByKey:Array<Int> = [];

	/**
	 * Whether a function put into the kind again the same is the one kept (`settle`): a kind of what the stages make afresh every
	 * build, where a stage's own kind keeps what it made by the function it was made from. And whether the stages share the kind
	 * (`IrStageMemos.sharedStage`).
	 */
	public final settles:Bool;

	public final shared:Bool;

	/** The family of the stage kinds that settle or not, and shared or not (`QueryKindBase.family`). */
	public static function family(settles:Bool, shared:Bool):String
		return "ir-stage" + (settles ? " settled" : "") + (shared ? " shared" : "");

	/** What divides a key's part from its function's name, in the name a report gives the key: no function name holds it. */
	static inline final PART_END = "\n";

	/**
	 * The kind of the stage `name` in `database`, persisted (ADR 0025, the step 3 plan's slice 3.3): a key by its function's name
	 * and part, a value by its number in `table`, with what the memo was made from (`made`) beside it: a function by its version,
	 * which the table maps to the function's number (`IrFunctionTable.version`).
	 */
	public function new(database:compiler.query.QueryDatabase, name:String, settles:Bool, shared:Bool,
			table:compiler.ir.codec.IrFunctionTable) {
		this.settles = settles;
		this.shared = shared;
		// Locals, so that naming a key does not read the queries before they are made.
		var byKey = functionsByKey, ownParts = parts, ownSharedParts = sharedParts;
		function keyName(key:Int):String
			return byKey.length > 0
				? partOf(key, byKey[key], shared ? null : ownParts,
				ownSharedParts) + PART_END + IrStageMemos.functionName(byKey[key])
				: IrStageMemos.functionName(key);
		// A store holds a key as its part, when the kind has parts, and its function's name (`readKey`).
		function writeKey(key:Int, output:compiler.query.QueryStore.QueryStoreWriter):Void {
			output.flag(byKey.length > 0);
			if (byKey.length == 0) {
				output.text(IrStageMemos.functionName(key));
				return;
			}
			output.text(partOf(key, byKey[key], shared ? null : ownParts, ownSharedParts));
			output.text(IrStageMemos.functionName(byKey[key]));
		}
		functions = database.register(new compiler.query.ComputedQueryKind<IrFunction>(name,
			settles ? compiler.ir.codec.IrFunctionStateEquality.same : IrStageMemos.sameObject, null, keyName));
		visits = new IrStageFacts.IrFactVisits<IrFunction>(functions);
		functions.persistAs(new compiler.query.QueryStore.QueryKeyIdentity(writeKey, readKey),
			new compiler.query.QueryStore.QueryValueCodec<IrFunction>((fn, slot, output) -> write(table, fn, slot,
			output),
			(input, slot) -> read(table, input, slot)), family(settles, shared));
	}

	/** The key a store holds as `writeKey` wrote it: its function's name is resolved once per segment (`functionKeys`). */
	function readKey(input:compiler.query.QueryStore.QueryStoreReader):Int {
		if (!input.flag())
			return input.named(IrStageMemos.functionKeys);
		var part = input.text(), named = input.named(IrStageMemos.functionKeys);
		return shared ? sharedKey(part, named) : partKey(this.part(part), named);
	}

	/**
	 * The part `key`, of the function whose name's number is `named`, is of: among `parts` (`partKey`), or `sharedParts` for a kind
	 * the stages share (`sharedKey`). Found by looking, as only a store asks, when it names the key.
	 */
	static function partOf(key:Int, named:Int, parts:Null<Map<String, Array<Int>>>,
			sharedParts:Map<String, Map<Int, Int>>):String {
		if (parts == null) {
			for (name => keys in sharedParts)
				if (keys.get(named) == key)
					return name;
		} else
			for (name => keys in parts)
				if (named < keys.length && keys[named] == key + 1)
					return name;
		throw new compiler.core.InternalError('the IR stage key $key is of no part');
	}

	/** What a memo was made from, besides a function: its name, or nothing it keeps. */
	static inline final INPUT_FUNCTION = 0;

	static inline final INPUT_NAME = 1;
	static inline final INPUT_NONE = 2;

	function write(table:compiler.ir.codec.IrFunctionTable, fn:IrFunction, slot:Int,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(table.numberOf(fn));
		var input = slot < inputs.length ? inputs[slot] : 0;
		output.int(input == FROM_NAME ? INPUT_NAME : input == 0 ? INPUT_NONE : INPUT_FUNCTION);
		if (input != FROM_NAME && input != 0)
			table.version(input, output);
		output.int(slot < summaries.length ? summaries[slot] : 0);
		var asked = asked(slot);
		output.int(asked == null ? 0 : asked.length);
		if (asked != null)
			for (request in asked) {
				output.int(request.kind);
				output.int(table.typeIndex(request.type));
				var name = request.name;
				output.int(name == null ? 0 : 1);
				if (name != null)
					output.text(name);
			}
	}

	function read(table:compiler.ir.codec.IrFunctionTable, input:compiler.query.QueryStore.QueryStoreReader,
			slot:Int):IrFunction {
		var fn = table.loadedAt(input.int()), from = switch input.int() {
			case INPUT_NAME: FROM_NAME;
			case INPUT_FUNCTION: table.loadedVersion(input);
			default: 0;
		}, summary = input.int(), count = input.int();
		var asked:Null<Array<IrStageRequest>> = count == 0 ? null : [for (_ in 0...count) {
			var kind = input.int(), type = table.typeAt(input.int()), named = input.int() != 0;
			new IrStageRequest(kind, type, named ? input.text() : null);
		}];
		if (slot >= 0)
			made(slot, from, summary, asked);
		return fn;
	}

	/** The keys of the functions of part `name` (`partKey`). */
	public function part(name:String):Array<Int> {
		var known = parts.get(name);
		if (known == null)
			parts.set(name, known = []);
		return known;
	}

	/** The key of the function whose name's number is `named` in the part `name`, whose keys are `keys` (`part`). */
	public inline function partKey(keys:Array<Int>, named:Int):Int
		return named < keys.length && keys[named] != 0 ? keys[named] - 1 : givePartKey(keys, named);

	function givePartKey(keys:Array<Int>, named:Int):Int {
		var key = functionsByKey.length;
		functionsByKey.push(named);
		if (named >= keys.length)
			compiler.query.QueryKind.QueryRead.extend(keys, named + 1 + (named >> 1));
		keys[named] = key + 1;
		return key;
	}

	/**
	 * In a kind that settles, `fn`, made by part `name` this build: last build's function of its name there when that is the same,
	 * else `fn`, frozen.
	 */
	public function settle(database:compiler.query.QueryDatabase, name:String, fn:IrFunction,
			builder:Null<compiler.ir.model.IrBodyBuilder>):IrFunction {
		fn.freezeBody(builder);
		return functions.put(database, sharedKey(name, fn.symbol.functionKey()), fn);
	}

	/** The key of the function whose name's number is `named` in part `name` of a kind the stages share. */
	public function sharedKey(name:String, named:Int):Int {
		var keys = sharedParts.get(name);
		if (keys == null)
			sharedParts.set(name, keys = []);
		var known = keys.get(named);
		if (known != null)
			return known;
		var key = functionsByKey.length;
		functionsByKey.push(named);
		keys.set(named, key);
		return key;
	}

	/** Whether `fn` is what the stage's memo holds for its name in the part whose keys are `keys` (`part`), or with no part. */
	public function keeps(keys:Null<Array<Int>>, fn:IrFunction):Bool {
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
			throw new compiler.core
				.InternalError('--check-reuse: stage $stage reused the summary of ${fn.name}, which differs from what it summarizes now');

	/** Records that the memo in `slot` was made from the input of version `input`, summarized as `summary`, asking for `asked`. */
	public function made(slot:Int, input:Int, summary:Int, asked:Null<Array<IrStageRequest>>):Void {
		if (slot >= inputs.length)
			compiler.query.QueryKind.QueryRead.extend(inputs, functions.capacity());
		inputs[slot] = input;
		if (summary != 0) {
			hasSummaries = true;
			if (slot >= summaries.length)
				compiler.query.QueryKind.QueryRead.extend(summaries, functions.capacity());
			summaries[slot] = summary;
		} else if (slot < summaries.length)
			summaries[slot] = 0;
		if (asked != null) {
			hasRequests = true;
			if (slot >= asks.length)
				compiler.query.QueryKind.QueryRead.extend(asks, functions.capacity());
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

	/** Lets go of every memo (`IrStageMemos.clear`). */
	public function clear():Void {
		functions.clear();
		inputs = [];
		summaries = [];
		hasSummaries = false;
		visits.clear();
		asks = [];
		requests = [];
		hasRequests = false;
		parts.clear();
		sharedParts.clear();
		functionsByKey.truncate(0);
	}
}

/**
 * What a whole-program step reads of each function, as a summary of the session's database (`QuerySummary`): each function, by its
 * name's number, contributes the items it names (the dispatchers it calls, the enums it mentions), each interned to a key by its
 * text, and the step reads the items some function names (`collect`). A function given as the same object as last run keeps its
 * contribution without being read (`QuerySummary.holdsFrom`, by `IrFunction.version`), so a run costs a compare per function and the
 * reading of those that changed. A step that runs at two places in the pipeline has a summary for each, as their functions differ.
 */
@:nullSafety(Strict)
class IrContributionSummary<T> {
	final keys:compiler.query.QuerySummary;

	/** The items' keys by text, and the items and their texts by key: a key is never given to another item. */
	final ids:Map<String, Int> = [];

	final items:Array<T> = [];
	final texts:Array<String> = [];

	/** The contribution of every function that names nothing, most of them: one array, not one each. */
	final none:Array<Int> = [];

	public function new(keys:compiler.query.QuerySummary)
		this.keys = keys;

	/**
	 * Writes the summary to a store with the functions of `table`: a contributor by its function's key, what it was made from as
	 * that function's version, and an item by its text and `codec` (ADR 0025 decision 9). `family` makes it again for a load.
	 */
	public function persist(table:compiler.ir.codec.IrFunctionTable, codec:IrSummaryItems<T>, family = ""):Void
		keys.persistAs(IrStageMemos.functionKeyIdentity, (key, output) -> output.text(texts[key]), input -> {
			// A key a store names takes its item when the segment's memos load, after its tables (`awaited`).
			var text = input.text(), known = ids.get(text);
			if (known != null)
				return known;
			var key = intern(text, cast null);
			awaited.set(key, true);
			return key;
		}, (key, output) -> codec.write(items[key], table, output), (key, input) -> {
			var item = codec.read(table, input, texts[key]);
			if (awaited.remove(key))
				items[key] = item;
		}, (version, output) -> table.version(version, output), input -> table.loadedVersion(input), family);

	/** The keys a store named that this process had not, until their items are read. */
	final awaited:Map<Int, Bool> = [];

	function intern(text:String, item:T):Int {
		var key = items.length;
		items.push(item);
		texts.push(text);
		ids.set(text, key);
		return key;
	}

	/**
	 * The items some function of `functions` names, each once, in the order of their keys: `read` gives what one function names, in
	 * the order it names them, and `text` an item's identity. With `checks` a kept contribution is read again and compared. The
	 * order is not the program's, so a caller orders what it makes of them itself.
	 */
	public function collect(database:compiler.query.QueryDatabase, functions:Array<IrFunction>,
			read:IrFunction->haxe.ds.ReadOnlyArray<T>,
			text:T->String, checks:Bool, what:String):Array<T> {
		var summary = keys;
		summary.open(database);
		for (fn in functions) {
			var key = fn.symbol.functionKey();
			if (summary.holdsFrom(database, key, fn.version)) {
				if (checks && !sameKeys(summary.contribution(key), keysOf(read(fn), text)))
					throw new compiler.core
						.InternalError('--check-reuse: the $what reused for ${fn.name} differ from its code');
				continue;
			}
			summary.contribute(database, key, keysOf(read(fn), text), fn.version);
		}
		summary.close(database);
		return [for (key in summary.keys(database)) items[key]];
	}

	function keysOf(named:haxe.ds.ReadOnlyArray<T>, text:T->String):Array<Int>
		return named.length == 0 ? none : [for (item in named) {
			var identity = text(item), known = ids.get(identity);
			known != null ? known : intern(identity, item);
		}];

	static function sameKeys(left:Null<Array<Int>>, right:Array<Int>):Bool {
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
@:nullSafety(Strict)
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
			output) -> output.int(table.typeIndex(compiler.ir.model.IrTypeIds.type(id))),
			(table, input, _) -> compiler.ir.model.IrTypeIds.id(table.typeAt(input.int())));

	/** Writes type ids (`IrTypeIds`) through the segment's identities. */
	public static function writeTypeIds(ids:Array<Int>, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.count(ids.length);
		for (id in ids)
			output.int(table.typeIndex(compiler.ir.model.IrTypeIds.type(id)));
	}

	public static function readTypeIds(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):Array<Int>
		return [for (_ in 0...input.count()) compiler.ir.model.IrTypeIds.id(table.typeAt(input.int()))];

	/** Writes `types` through the segment's identities. */
	public static function writeTypes(types:Array<compiler.ir.model.Ir.IrType>, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(types.length);
		for (type in types)
			output.int(table.typeIndex(type));
	}

	public static function readTypes(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):Array<compiler.ir.model.Ir.IrType>
		return [for (_ in 0...input.count()) table.typeAt(input.int())];
}

/**
 * The name a stage registers a contribution memo under (`IrStageMemos.contribution`), typed with what the memo keeps: a stage
 * declares its key once, so no two stages share a memo by accident.
 */
@:nullSafety(Strict)
class IrContributionKey<T> {
	public final name:String;

	public function new(name:String)
		this.name = name;
}

/** A contribution a memo keeps, with the last build that used it. */
@:nullSafety(Strict)
class IrContribution<T> {
	public final value:T;
	public var used:Int;

	public function new(value:T, used:Int) {
		this.value = value;
		this.used = used;
	}
}

/**
 * What a whole-program step reads of each function, by the function's version (`IrFunction.version`): the same function object
 * has the same contribution, so it is not read again. A version names one function, so the versions a
 * function has at different stages are different entries. What a build did not use is dropped when the next one starts.
 */
@:nullSafety(Strict)
class IrContributionMemo<T> {
	final entries:Map<Int, IrContribution<T>> = [];
	var build = 0;
	var count = 0;
	var usedLastBuild = 0;
	var used = 0;

	public function new() {}

	/** Starts `forBuild`: what the last build did not use is dropped. */
	public function begin(forBuild:Int):Void {
		var lastBuild = build;
		build = forBuild;
		usedLastBuild = used;
		used = 0;
		if (count > usedLastBuild) {
			var stale = [for (version => entry in entries) if (entry.used < lastBuild) version];
			for (version in stale)
				entries.remove(version);
			count -= stale.length;
		}
	}

	/** The contribution of the function of `version`, or null; one returned counts as used. */
	public function get(version:Int):Null<T> {
		var entry = entries.get(version);
		if (entry == null)
			return null;
		if (entry.used != build) {
			entry.used = build;
			used++;
		}
		return entry.value;
	}

	/** Keeps `value` as the contribution of the function of `version`. */
	public function keep(version:Int, value:T):Void {
		if (!entries.exists(version))
			count++;
		entries.set(version, new IrContribution(value, build));
		used++;
	}
}

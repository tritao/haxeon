package compiler.backend.hl.incremental;

import compiler.backend.hl.IrSharedRuntimeCalls.SharedCalls;
import compiler.ir.Ir.IrNative;
import compiler.ir.IrFunction;
import compiler.ir.analysis.IrEdges;
import compiler.ir.analysis.IrNonNullFields.IrFieldKeys;
import compiler.ir.analysis.IrNonNullFields.IrFieldStores;
import compiler.ir.reuse.IrFunctionValues;
import compiler.ir.reuse.IrStageMemos.IrContributionSummary;
import compiler.ir.reuse.IrWalkMemo;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * The HashLink backend's steps over the final IR as kinds of the session's database (docs/design/QUERY_ENGINE.md, slice 6): what
 * each works out from one function alone, kept while the function is the same object (`IrFunctionValues`, `IrContributionSummary`),
 * the plain build's reachability walk (`IrWalkMemo`), whose result holds while what it read of the program did not change, and
 * what lowering made of each function (`lowered`), which holds while the facts it read did not change. The copies of the session
 * state share them; a compile that keeps no session has none.
 */
class HlFunctionQueries {
	public final database:QueryDatabase;

	/** The text of each function and declaration in the runtime ABI (`RuntimeAbi.describe`). */
	public final abi:compiler.abi.RuntimeAbi.RuntimeAbiTexts;

	/** The runtime natives each function's rows call (`HlLower.discoverRuntimeNatives`). */
	public final natives:IrFunctionValues<haxe.ds.ReadOnlyArray<IrNative>>;

	/** The field stores each function makes (`IrNonNullFields`), with the field keys they name, which only grow. */
	public final fieldStores:IrFunctionValues<IrFieldStores>;

	public final fieldKeys = new IrFieldKeys();

	/** Each function's form with its runtime calls through helpers (`IrSharedRuntimeCalls`), and the helpers by name. */
	public final sharedCalls:IrFunctionValues<SharedCalls>;

	/** The stages' memos, which hold packed between builds the forms the backend makes of functions as they do their own. */
	final stageMemos:compiler.ir.reuse.IrStageMemos;

	public final sharedHelpers:compiler.ir.reuse.IrNamedHelpers;

	/** The enums each function may need boxed descriptors of (`IrEnumRuntimeTypes.declarations`). */
	public final enumUses:IrContributionSummary<String>;

	/** The plain build's walk from the entry and its trim of the tables (`HlPlainBuild.reachable`). */
	public final plainReach:IrWalkMemo<IrEdges, HlPlainBuild.HlPlainNames>;

	/** Each function's edges, as `plainReach` reads them, kept with the store (`edgesOf`). */
	final bodyEdges:IrFunctionValues<IrEdges>;

	/**
	 * By the number of a function's name, what a plain build's lowering made of it: its code and requests, kept while the function is
	 * its source or equal to it and every fact the lowering read (`HlLoweringView`) has the value it read. Nothing reads a memo through
	 * the database, so a value made again is not compared. A query store keeps them (`HlLoweredStore`).
	 */
	public final lowered:ComputedQueryKind<HlLoweredFunction>;

	/** Which memos of `lowered` read a fact of lowering that changed (`IrFactVisits`), and the run they are marked for. */
	final loweredVisits:compiler.ir.reuse.IrStageFacts.IrFactVisits<HlLoweredFunction>;

	var loweringRun = 0;
	var previousLowering = 0;

	/**
	 * What the last lowering run read of the program and the revision it started in (`HlLastLowering`), at key 0: a run right after
	 * it that reads the same marks no reader without bringing each fact up to date (`startLowering`). A written value that names
	 * memos (`WrittenQueryKind`, `namesMemos`), registered after every other kind of the session (`registerWarmCaches`): a build
	 * not taken leaves none, and so does a rollback that drops memos, which may be the ones the marks would have kept.
	 */
	public final lastLowering = new compiler.query.WrittenQueryKind<HlLastLowering>("hl-warm last-lowering", true);

	/** Whether `lowered` has been loaded/used in this process (false on a fresh restart while lazy-load is still pending). */
	public var loweredLoaded(default, null) = false;

	/** The facts lowering reads, of the session's kind of them (`IrStageFacts`), and the answers they were worked out from. */
	public final facts:compiler.ir.reuse.IrStageFacts;

	public final loweringAnswers = new compiler.backend.hl.lower.HlLoweringView.HlLoweringAnswers();

	/** How many tables lowering made (`HlLoweredTables.serial`). */
	var tablesNumbered = 0;

	/**
	 * By slot of `lowered`, the tables (`HlLoweredTables.serial`) the last build that kept the memo relocated it into, and the index
	 * of its type there, doubled, plus one when some index it uses moved (`HlLink.relocate`): a build whose tables extend those
	 * relocates it the same, as every request it makes keeps its answer.
	 */
	final relocatedIn:Array<Int> = [];

	final relocatedAs:Array<Int> = [];

	/** The non-null fields the last build's lowering read (`IrNonNullFields.of`), which a build that reads the same takes. */
	public var nonNullFields:Null<compiler.ir.analysis.IrNonNullFields> = null;

	/** The numbers of the requests the lowered functions made (`HlLoweredFunction.keys`), which only grow. */
	public final requestKeys = new HlRequestKeys();

	/** The encoded HashLink module sections of the last plain build, persisted in the query store (ADR 0025, Slice C3). */
	public final storedSections:compiler.backend.hl.persistence.StoredHlSections;

	/** The section manifest of the last plain build, for O(changed) dirty-section skipping across restarts. */
	public final storedManifest:compiler.backend.hl.persistence.StoredHlManifest;

	public function new(database:QueryDatabase, stageMemos:compiler.ir.reuse.IrStageMemos,
			table:compiler.ir.codec.IrFunctionTable) {
		this.database = database;
		this.stageMemos = stageMemos;
		facts = stageMemos.stageFacts;
		var store = database.registerTable(new compiler.backend.hl.persistence.HlLoweredStore(requestKeys, table)),
			name = (key:Int) -> compiler.ir.IrSymbol.ofFunctionKey(key).name;
		lowered = database.register(new ComputedQueryKind<HlLoweredFunction>("hl-lowered",
			(left, right) -> left == right, null,
			name)
			.persistLazyAs(compiler.ir.reuse.IrStageMemos.functionKeyIdentity,
			new compiler.query.QueryStore.QueryValueCodec<HlLoweredFunction>((entry, _, output) -> store.write(entry,
			output),
			(input, _) -> store.read(input)).withBatchSave(store.prepareBatch, store.finishBatch),
			() -> store.segmentReader(), store));
		loweredVisits = new compiler.ir.reuse.IrStageFacts.IrFactVisits<HlLoweredFunction>(lowered);
		facts.printWith(compiler.backend.hl.lower.HlLoweringView.SPACE, loweringAnswers);
		abi = new compiler.abi.RuntimeAbi.RuntimeAbiTexts(database);
		natives = new IrFunctionValues<haxe.ds.ReadOnlyArray<IrNative>>(database, "hl-runtime-natives", sameNatives)
			.persistAs(table, new compiler.query.QueryStore.QueryValueCodec<haxe.ds.ReadOnlyArray<IrNative>>((found, _,
			output) -> writeNatives(found, table, output),
			(input, _) -> readNatives(table, input)));
		var fieldKeyTable = fieldKeys;
		fieldStores = new IrFunctionValues<IrFieldStores>(database, "hl-field-stores",
			(left, right) -> left.same(right))
			.persistAs(table, new compiler.query.QueryStore.QueryValueCodec<IrFieldStores>((stores, _,
			output) -> IrFieldStores.write(stores, fieldKeyTable, output),
			(input, _) -> IrFieldStores.read(fieldKeyTable, input)));
		sharedCalls = new IrFunctionValues<SharedCalls>(database, "hl-shared-calls", SharedCalls.same)
			.persistAs(table, new compiler.query.QueryStore.QueryValueCodec<SharedCalls>((form, _,
			output) -> SharedCalls.write(form, table, output),
			(input, _) -> SharedCalls.read(table, input)));
		// Kept with the store, so a restart is handed the helper its lowering was made from.
		sharedHelpers = new compiler.ir.reuse.IrNamedHelpers(database, table, "hl-shared-helpers");
		enumUses =
			new IrContributionSummary<String>(database.register(new compiler.query.QuerySummary("hl-enum-uses")));
		enumUses.persist(table, compiler.ir.reuse.IrStageMemos.IrSummaryItems.texts());
		bodyEdges = new IrFunctionValues<IrEdges>(database, "hl-body-edges", IrEdges.same)
			.persistAs(table, new compiler.query.QueryStore.QueryValueCodec<IrEdges>((edges, _,
			output) -> IrEdges.write(edges, table, output),
			(input, _) -> IrEdges.read(table, input)));
		plainReach = database.register(new IrWalkMemo<IrEdges, HlPlainBuild.HlPlainNames>("hl-plain-reach",
			IrEdges.same))
			.persistResultAs(table, bodyEdges.of, (names, _, output) -> {
				compiler.ir.reuse.IrStageMemos.IrResultCodec.writeSymbolSet(names.reachable, output);
				compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(names.natives, output);
				compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(names.globals, output);
				compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(names.classes, output);
			}, (_, input) -> {
			var reachable = compiler.ir.reuse.IrStageMemos.IrResultCodec.readSymbolSet(input),
				natives = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				globals = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				classes = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input);
			{
				reachable: reachable,
				natives: natives,
				globals: globals,
				classes: classes
			};
		});
		storedSections = database.register(new compiler.backend.hl.persistence.StoredHlSections());
		storedManifest = database.register(new compiler.backend.hl.persistence.StoredHlManifest(table));
	}

	/** The edges of `fn` for `plainReach`, kept by the function: read from its body only when the session has none for it. */
	public inline function edgesOf(fn:IrFunction):IrEdges
		return bodyEdges.made(fn, fn -> IrEdges.ofModule(fn));

	/** A number for the tables a build's lowering makes, which no other tables of the session have. */
	public function numberTables():Int
		return ++tablesNumbered;

	/**
	 * Starts lowering a build's functions in the run of lowering's facts in `view.space` (`HlLoweringView`): brings the facts the memos
	 * read up to date and marks the readers of those that changed, so `loweredFor` verifies only those.
	 */
	public function startLowering(view:compiler.backend.hl.lower.HlLoweringView):Void {
		loweredLoaded = true;
		var space = view.space, previous = lastLowering.value(0);
		previousLowering = facts.previousRun(space);
		if (!database.checkReuse && previous != null && previousLowering == previous.revision
			&& view.sameFacts(previous.inputs))
			facts.markReadersUnchanged(database, space, loweredVisits);
		else
			facts.markReaders(database, space, loweredVisits);
		loweringRun = facts.runOf(space);
		var inputs = view.inputs();
		lastLowering.write(0, inputs == null ? null : new HlLastLowering(inputs, database.revision));
	}

	/** Keeps `form` as `fn`'s with its runtime calls through helpers (`sharedCalls`), to be held packed between builds. */
	public function keepSharedCalls(fn:IrFunction, form:SharedCalls):SharedCalls {
		var kept = sharedCalls.keep(fn, form), result = kept.result;
		if (result != null)
			stageMemos.keptFunction(fn, result);
		return kept;
	}

	/** Registers the written values (`lastLowering`) with the database, after every other kind of the session (`SessionScope`). */
	public function registerWarmCaches():Void
		database.register(lastLowering);

	/**
	 * The memo of what lowering made of `fn` in `slot` of `lowered`, when it holds for `fn`: made from `fn` or from a function equal
	 * to it, which `fn` then replaces as its source, and nothing it read changed. A memo verified in lowering's last run that read
	 * no fact that changed since is taken without verifying each fact it read (`startLowering`). Null otherwise.
	 */
	public function loweredFor(slot:Int, fn:IrFunction):Null<HlLoweredFunction> {
		var verified = lowered.verifiedIn(slot);
		if (verified == 0)
			return null;
		var entry = lowered.value(slot), source = entry.source;
		if (source == null || source != fn && !compiler.ir.codec.IrFunctionStateEquality.same(source, fn))
			return null;
		if (previousLowering != 0 && verified == previousLowering && loweredVisits.unchanged(slot, loweringRun)) {
			if (database.checkReuse && !lowered.current(database, slot))
				throw new compiler.core
					.InternalError('--check-reuse: the lowering of ${fn.name} was taken as held, but a fact it read changed');
			lowered.hold(database, slot);
		} else if (!lowered.current(database, slot))
			return null;
		else
			loweredVisits.verified(slot, facts);
		if (source != fn) {
			entry = entry.from(fn);
			lowered.replace(slot, entry);
		}
		return entry;
	}

	/**
	 * Whether the memo in `slot` of `lowered` has its lowering facts up to date at the current revision, without decoding its
	 * lazy `HlLoweredFunction` payload from the query store. Updates `verifiedAt` when current.
	 */
	public function isLoweredCurrent(slot:Int):Bool {
		var verified = lowered.verifiedIn(slot);
		if (verified == 0)
			return false;
		if (previousLowering != 0 && verified == previousLowering && loweredVisits.unchanged(slot, loweringRun)) {
			if (database.checkReuse && !lowered.current(database, slot))
				throw new compiler.core
					.InternalError('--check-reuse: the lowering memo in slot $slot was taken as held, but a fact it read changed');
			lowered.hold(database, slot);
			return true;
		}
		if (!lowered.current(database, slot))
			return false;
		loweredVisits.verified(slot, facts);
		return true;
	}

	/** Whether the memo in `slot` was last relocated into the tables numbered `serial` (`relocated`). */
	public inline function relocatedInto(slot:Int, serial:Int):Bool
		return slot < relocatedIn.length && relocatedIn[slot] == serial;

	/** The index of the type of the memo in `slot` in the tables it was last relocated into. */
	public inline function relocatedType(slot:Int):Int
		return relocatedAs[slot] >> 1;

	/** Whether some index the memo in `slot` uses moved in the tables it was last relocated into. */
	public inline function relocatedMoves(slot:Int):Bool
		return (relocatedAs[slot] & 1) != 0;

	/** Records that the memo in `slot` was relocated into the tables numbered `serial`, with its type at `type`. */
	public function relocated(slot:Int, serial:Int, type:Int, moves:Bool):Void {
		if (slot >= relocatedIn.length) {
			compiler.query.QueryKind.QueryRead.extend(relocatedIn, lowered.capacity());
			compiler.query.QueryKind.QueryRead.extend(relocatedAs, lowered.capacity());
		}
		relocatedIn[slot] = serial;
		relocatedAs[slot] = (type << 1) | (moves ? 1 : 0);
	}

	/** Keeps `entry`, which lowering made of the function in `slot` of `lowered` as it began (`ComputedQueryKind.begin`). */
	public function keepLowered(slot:Int, entry:HlLoweredFunction):Void {
		lowered.endChanged(database, slot, entry);
		loweredVisits.readersOf(slot, facts);
	}

	/** Whether two lists of natives name the same ones in the same order. */
	/** Writes the runtime natives a function calls, types through the segment's identities (ADR 0025 decision 9). */
	static function writeNatives(found:haxe.ds.ReadOnlyArray<IrNative>, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(found.length);
		for (native in found) {
			output.text(native.name);
			output.text(native.library);
			output.text(native.symbol);
			compiler.ir.reuse.IrStageMemos.IrSummaryItems.writeTypes(native.arguments, table, output);
			output.int(table.typeIndex(native.result));
			var dependencies = native.generatedFunctionDependencies;
			output.int(dependencies == null ? -1 : dependencies.length);
			if (dependencies != null)
				for (name in dependencies)
					output.text(name);
		}
	}

	static function readNatives(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):haxe.ds.ReadOnlyArray<IrNative>
		return [for (_ in 0...input.count()) {
			var name = input.text(),
				library = input.text(),
				symbol = input.text(),
				arguments = compiler.ir.reuse.IrStageMemos.IrSummaryItems.readTypes(table, input),
				result = table.typeAt(input.int()),
				count = input.int();
			var native:IrNative = count < 0 ? {
				name: name,
				library: library,
				symbol: symbol,
				arguments: arguments,
				result: result
			} : {
				name: name,
				library: library,
				symbol: symbol,
				arguments: arguments,
				result: result,
				generatedFunctionDependencies: [for (_ in 0...count) input.text()]
			};
			native;
		}];

	static function sameNatives(left:haxe.ds.ReadOnlyArray<IrNative>, right:haxe.ds.ReadOnlyArray<IrNative>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].name != right[index].name || left[index].symbol != right[index].symbol)
				return false;
		return true;
	}
}

/** What a lowering run read of the program (`HlLoweringView.inputs`) and the revision it started in (`HlFunctionQueries.lastLowering`). */
final class HlLastLowering {
	public final inputs:compiler.backend.hl.lower.HlLoweringView.HlLoweringInputs;
	public final revision:Int;

	public function new(inputs:compiler.backend.hl.lower.HlLoweringView.HlLoweringInputs, revision:Int) {
		this.inputs = inputs;
		this.revision = revision;
	}
}

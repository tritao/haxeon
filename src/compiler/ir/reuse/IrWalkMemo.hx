package compiler.ir.reuse;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.IrTypeIds;
import compiler.ir.analysis.IrEdges;
import compiler.ir.analysis.IrEdges.IrEdgeGivers;
import compiler.query.NarrowColumn;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;

/** Whether the walk looks up operations by provider row in addition to its recorded function reads. */
enum abstract IrProviderDependency(Int) {
	var ReadsProviders = 0;
	var IgnoresProviders = 1;
}

/** Whether the walk reads class `IrObject.methods` tables beyond the function list itself. */
enum abstract IrMethodDependency(Int) {
	/** Reads class method tables directly; any change to `object.methods` invalidates key 0. */
	var ReadsMethods = 0;

	/** Never reads `object.methods`; adding or removing inert method entries leaves key 0 unchanged. */
	var IgnoresMethods = 1;

	/** Reads `object.methods` only for non-inert functions (or methods rejected by `inertMethod`). */
	var IgnoresInertMethods = 2;
}

/** What a program adds to what a held walk read of the one before, when it changes nothing else the walk read (`IrWalkMemo.end`). */
typedef IrWalkGrowth = {
	/** The functions the walk's list did not have. */
	final joined:Array<IrFunction>;

	/** The functions the walk read that now give edges it has not followed, and still give each they gave first. */
	final changed:Array<IrFunction>;

	/** The classes the tables did not have. */
	final classes:Array<IrObject>;

	/** The classes the tables had, which hold every type they held in other fields or have more methods (`IrWalkTables.widenedBy`). */
	final widened:Array<compiler.ir.reuse.IrWalkTables.IrWidenedClass>;
}

/**
 * A whole-program walk or step at one place in the pipeline as a kind of the session's database (docs/design/QUERY_ENGINE.md,
 * Whole-program steps): what it reads, settled once per build (`settle`), and the memo of its result, whose reads are keys of the
 * kind. Key 0 is what its caller gave it, the program's tables (`IrWalkTables`) and the names, order, retention and provider rows
 * of the functions it may read; for the function whose name's number is `k`, key `2k + 1` is its summary `S` (its edges,
 * `IrEdges`, or what a step reads of it), read where the walk follows it (`summary`) and made the first time a walk does,
 * and key `2k + 2` its signature, read where the walk reads its arguments' or result's types (`signature`). Each changes when what it stands for does: a function given
 * as the same object as last build is not looked at, one that is not is compared by its role, its signature and, when a walk
 * read its summary, its summary (`same`). The memo holds while none of its reads changed since it was verified, and a build then
 * takes its result without walking (`kept`): an edit of a signature only the walks that read it decide again.
 *
 * A function that joins or leaves the walk's functions (one the prune made live or dead) changes key 0, unless the walk declares
 * which summaries are inert (`inertWhen`): a summary that gives the walk nothing, so that the walk finds the same with the function
 * as without it. Then a function that joins or leaves with an inert summary, that is reached only (neither kept nor exposed), serves
 * no provider row the walk observes and that no class's method names (walks look those up by name) changes only its own keys, while the functions
 * both lists hold stay in the same order; a flip of liveness then costs only the walks the function gives something to
 * (docs/design/REACHABILITY_WALK.md, "Liveness per function"). With `--check-reuse` a memo held across such a change is walked again
 * and its result compared with the one held.
 *
 * A step persisted (`persistAs`, ADR 0025 decision 9) writes its memo to a query store: a digest of the tables, what it was given,
 * the functions it settled through the function table (the store's own objects after a restart), their summaries, its reads and
 * its result. A restarted process takes the memo while the program's tables have that digest and it is given those functions, so
 * the step is not run again from their bodies.
 */
class IrWalkMemo<S, R> extends QueryKindBase {
	var tables:Null<IrWalkTables> = null;
	var given:Array<String> = [];
	var givenTypes:Array<Int> = [];

	/** The keys of the functions in their order, and by key the function settled last and its summary (none for a walk without). */
	var order = new NarrowColumn();

	/** Whether no two functions of `order` have the same key: `functions` then holds the one at each place, by its key. */
	var distinctKeys = false;

	/** The stage run (`IrStageRun.number`) whose functions `functions` holds, when a stage's `prepareRun` settled it; else 0. */
	var settledRun = 0;

	/** How many times `settle` compared the positions a stage run said changed alone (`IrStageRun.changed`). */
	public var settledByChanges(default, null) = 0;

	/** Where the build under way notes what is compared here, set by the session (`IrStageMemos.startBuild`). */
	public var visits:Null<IrStageVisits> = null;

	var functions = new IrFunctionList();
	var summaries:Array<Null<S>> = [];

	/** The entries `summaries` has room for since it was last held between builds (`Arrays.fitted`). */
	var summariesRoom = 0;

	/** Highest revision written into `changes`; when `<= verified`, `kept` skips scanning `reads`. */
	var maxChangedRevision = 0;

	/** Whether two summaries of a function say the same to the walk. */
	final same:(S, S) -> Bool;

	/** What reads a function's summary in the build under way (`settle`), for `--check-reuse`. */
	var reader:Null<(IrFunction) -> S> = null;

	/** The memo: the result, the keys its walk read (key 0 first), and the revision it was last verified at. */
	var result:Null<R> = null;

	final reads = new NarrowColumn();
	var verified = 0;
	var recording = false;

	/**
	 * The edges the walk followed, each with the function that gave it first, and those a summary gives (`followEdges`); null for a
	 * step that reads more of a function than its edges, and for a memo a store gave.
	 */
	var followed:Null<IrEdgeGivers> = null;

	var edgesOf:Null<(S) -> IrEdges> = null;

	/** How the walk goes on from where it ended with what an edit added, giving its new result, or null when it cannot (`end`). */
	var goOn:Null<(IrProgram, IrWalkGrowth) -> Null<R>> = null;

	/** What the program settled last adds to what the walk read, while it changes nothing else the walk read. */
	var growth:Null<IrWalkGrowth> = null;

	/** `--check-reuse` in the walk under way: each summary it reads is read again from its function and compared. */
	var checking = false;

	/**
	 * By key, the walk that last read the function's keys, shifted left by two, and which it read (1 its summary, 2 its signature),
	 * so a walk records each read once.
	 */
	var readMarks = new NarrowColumn();

	/** Function keys whose presence in the walk's function list was checked (`presence`), invalidating `settleMembership` if one joins or leaves. */
	final presenceReads:Array<Int> = [];

	/** By function key, the walk (`walks`) that last recorded its presence in `presenceReads`. */
	var presenceMarks:Array<Int> = [];
	var presenceSparse:Null<Map<Int, Int>> = null;
	var presenceSparseWalk = 0;
	var presenceSparseCount = 0;

	var walks = 0;

	/** How a persisted memo is written to a store and read back (`persistAs`); null for a memo a new process starts without. */
	var table:Null<compiler.ir.codec.IrFunctionTable> = null;

	var writeSummary:Null<(S, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void> = null;
	var readSummary:Null<(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> S> = null;
	var writeResult:Null<(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void> = null;
	var readResult:Null<(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> R> = null;

	/** Looks up a changed function's previous summary from its persisted `IrFunctionValues` (`persistResultAs`). */
	var lookupSummary:Null<(IrFunction) -> Null<S>> = null;

	/** The digest of the tables of a memo a store gave, until a build compares its program's tables with it (`settle`). */
	var storedTables:Null<std.bytes.Bytes> = null;

	/** The revision the memo last changed at (its tables, what it was given, a function settled, its result), for `save`. */
	var changedIn = 0;

	/** Which summaries give the walk nothing (`inertWhen`); null for a walk every function that joins or leaves changes. */
	var inert:Null<(S) -> Bool> = null;
	var providers:IrProviderDependency = ReadsProviders;
	var methodsPolicy:IrMethodDependency = ReadsMethods;
	var inertMethod:Null<(IrProgram, IrObject, IrFunction) -> Bool> = null;

	/** Inert arrivals become dependencies of the held result after checking its previous reads. */
	final joinedReads:Array<Int> = [];

	/** Whether functions joined or left with inert summaries since the memo was last verified (`--check-reuse` walks it again). */
	var joinedInert = false;

	/** The result held across functions that joined or left, which `--check-reuse` walked again to compare (`end`). */
	var heldAcrossJoins:Null<R> = null;

	/** The functions the classes' methods name, and the tables they were read of (`settleMembership`). */
	var methodNames:Null<Map<String, Bool>> = null;

	var methodsOf:Null<IrWalkTables> = null;

	/** How many times the walk ran (`begin`), for tests that tell a held walk from one walked again. */
	public var walkCount(get, never):Int;

	inline function get_walkCount():Int
		return walks;

	/** How many times the walk went on from where it ended (`grown`), for tests. */
	public var growCount(default, null) = 0;

	/** How many times `--check-reuse` walked again a memo held across functions that joined or left, and found the same. */
	public var checkedJoins(default, null) = 0;

	public function new(name:String, @:escaping same:(S, S) -> Bool) {
		super(name);
		this.same = same;
		settled = true;
		changes.push(0);
	}

	/** Writes the memo to query stores with these codecs, its functions and types through `table`. */
	public function persistAs(table:compiler.ir.codec.IrFunctionTable,
			@:escaping writeSummary:(S, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readSummary:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> S,
			@:escaping writeResult:(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readResult:(compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreReader) -> R):IrWalkMemo<S, R> {
		// One memo, whose keys only it reads.
		keyIdentity = compiler.query.QueryStore.QueryKeyIdentity.unnamed();
		this.table = table;
		this.writeSummary = writeSummary;
		this.readSummary = readSummary;
		this.writeResult = writeResult;
		this.readResult = readResult;
		return this;
	}

	/**
	 * Writes the memo to query stores without duplicating per-function summaries: when `lookupSummary` is given, a changed
	 * function's previous summary is looked up lazily from its persisted `IrFunctionValues`; when null, the walk has no summaries.
	 */
	public function persistResultAs(table:compiler.ir.codec.IrFunctionTable,
			lookupSummary:Null<(IrFunction) -> Null<S>>,
			@:escaping writeResult:(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readResult:(compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreReader) -> R):IrWalkMemo<S, R> {
		keyIdentity = compiler.query.QueryStore.QueryKeyIdentity.unnamed();
		this.table = table;
		this.lookupSummary = lookupSummary;
		this.writeResult = writeResult;
		this.readResult = readResult;
		return this;
	}

	/**
	 * Declares the summaries that give the walk nothing: with or without a function whose summary `inert` accepts, the walk finds the
	 * same, reading nothing else of it but its signature where it records that (`signature`). Such a function joins or leaves the
	 * walk's functions without changing key 0 (`settle`). Only steps that never look up providers can ignore
	 * the provider row of an otherwise inert function.
	 */
	public function inertWhen(@:escaping inert:(S) -> Bool,
			providers:IrProviderDependency = ReadsProviders,
			methods:IrMethodDependency = ReadsMethods,
			@:escaping ?inertMethod:(IrProgram, IrObject, IrFunction) -> Bool):IrWalkMemo<S, R> {
		this.inert = inert;
		this.providers = providers;
		this.methodsPolicy = methods;
		this.inertMethod = inertMethod;
		return this;
	}

	override function supportsLazyLoad():Bool
		return true;

	/** Each section writes the entire walk or an explicit absence. Its function table still spans all segments. */
	override function replacesEarlierSegments():Bool
		return true;

	override function requiredTable():Null<compiler.query.QueryStore.QueryObjectTable>
		return table;

	override function finishLoad():Void
		settled = true;

	/** Calls `visit` with every non-null summary currently held by this walk. */
	public function eachSummary(visit:(S) -> Void):Void {
		for (summary in summaries)
			if (summary != null)
				visit(cast summary);
	}

	/** Holds the pages of `functions` in common with the lists `pool` has seen (`IrFunctionList.share`). */
	public function shareFunctions(pool:IrFunctionList.IrFunctionPagePool):Void
		functions.share(pool);

	override function releaseScratch():Void {
		super.releaseScratch();
		order.narrow();
		readMarks.narrow();
		reads.narrow();
		if (summaries.length > summariesRoom) {
			summariesRoom = compiler.core.Arrays.roomFor(summaries.length);
			summaries = compiler.core.Arrays.fitted(summaries);
		}
		var givers = followed;
		if (givers != null)
			givers.keepCold();
		if (presenceMarks.length > 0)
			presenceMarks = [];
		presenceSparse = null;
		presenceSparseWalk = 0;
		presenceSparseCount = 0;
	}

	override public function memoryUsage():compiler.query.QueryMemoryClass.QueryKindMemory {
		var live = 0;
		for (key in 0...functions.length)
			if (functions[key] != null)
				live++;
		var bytes = order.bytes() + changes.bytes() + reads.bytes() + readMarks.bytes() + (presenceReads.length
			+ joinedReads.length + givenTypes.length) * 4 + (functions.length + summaries.length
			+ given.length) * 8;
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: functions.length,
			liveEntries: live,
			estimatedBytes: bytes,
			historyBytes: 0,
			scratchBytes: recordedScratchBytes() + presenceMarks.length * 4
				+ (presenceSparse == null ? 0 : presenceSparseCount * 16 + 64)
		};
	}

	/**
	 * Brings each key up to date with `program`, the walk's `functions` in order, what its caller gives it as names and type ids, and,
	 * with `read`, the functions' summaries. A stage's `run` (`IrFunctionPass.prepareRun`) whose `since` is the run the memo last
	 * settled tells which positions changed: those alone are compared.
	 */
	public function settle(database:QueryDatabase, program:IrProgram, functions:Array<IrFunction>, given:Array<String>,
			givenTypes:Array<Int>, read:Null<(IrFunction) -> S>,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		ensureLoaded();
		// A memo verified in this revision is told apart from what changes now by a revision of its own.
		var revision = verified == database.revision ? database.advance() : database.revision,
			known = tables,
			whole = false;
		reader = read;
		growth = goOn == null || result == null || maxChangedRevision > verified ? null : {
			joined: [],
			changed: [],
			classes: [],
			widened: []
		};
		var methodAdded:Null<Array<{object:IrObject, method:IrObjectMethod}>> = null,
			methodRemoved:Null<Array<{object:IrObject, method:IrObjectMethod}>> = null;
		if (known == null || !known.holds(program)) {
			var grows = growth;
			if (grows != null && (known == null || !known.grownClasses(program, grows.classes, grows.widened)))
				growth = null;
			var handledMethodOnly = false;
			if (known != null && inert != null && read != null && methodsPolicy != ReadsMethods) {
				var added:Array<{object:IrObject, method:IrObjectMethod}> = [],
					removed:Array<{object:IrObject, method:IrObjectMethod}> = [];
				if (known.methodChanges(program, added, removed)) {
					handledMethodOnly = true;
					methodAdded = added;
					methodRemoved = removed;
					methodNames = null;
					methodsOf = null;
				}
			}
			var made = IrWalkTables.of(program), stored = storedTables;
			tables = made;
			storedTables = null;
			// A memo a store gave holds for tables with the digest it was written with.
			if (!handledMethodOnly && (known != null || !sameDigest(stored, made))) {
				changedIn = revision;
				whole = true;
			}
		}
		if (!IrObjectTools.sameNames(given, this.given) || !IrTypeIds.sameList(givenTypes, this.givenTypes)) {
			this.given = given;
			this.givenTypes = givenTypes;
			changedIn = revision;
			whole = true;
			growth = null;
		}
		var order = this.order,
			kept = this.functions,
			count = functions.length,
			joins = inert != null && read != null,
			membership = count != order.length || methodAdded != null || methodRemoved != null;
		if (membership && !joins)
			whole = true;
		var prevCount = distinctKeys ? order.length : -1,
			changed = run != null && run.since != 0 && run.since == settledRun ? run.changed : null;
		var told = !whole && prevCount == count && changed != null, noted = visits;
		if (noted != null)
			noted.add(kindName, count, told && changed != null ? changed.length : count);
		// Whichever way it settles, what it keeps (`functions`) is this run's functions.
		settledRun = run == null ? 0 : run.number;
		if (whole && !joins && !database.checkReuse && prevCount >= 0 && tables != null
			&& (count == prevCount + 1 || prevCount == count + 1)
			&& ((known != null && known.holds(program)) || growth != null)) {
			var prevLen = prevCount,
				prefixLen = 0,
				minLen = count < prevLen ? count : prevLen;
			while (prefixLen < minLen && functions[prefixLen].symbol.functionKey() == order[prefixLen])
				prefixLen++;
			var suffixLen = 0, maxSuffix = minLen - prefixLen;
			while (suffixLen < maxSuffix
				&& functions[count - 1 - suffixLen].symbol.functionKey() == order[prevLen - 1 - suffixLen])
				suffixLen++;
			var midCur = count - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
			if (midCur == 1 && midPrev == 0) {
				var added = functions[prefixLen], addedKey = added.symbol.functionKey();
				if (addedKey >= kept.length || kept[addedKey] == null) {
					inline function ensureKey(k:Int):Void {
						if (k >= kept.length) {
							var named = compiler.ir.IrSymbol.functionKeysGiven(), length = named + (named >> 4);
							if (k >= length)
								length = k + 1;
							kept.resize(length);
							readMarks.extend(length);
							changes.extend(2 * length + 1);
						}
						if (read != null && k >= summaries.length)
							summaries.resize(kept.length);
					}
					ensureKey(addedKey);
					settleFunction(addedKey, added, null, false, read, revision);
					for (index in 0...prefixLen) {
						var fn = functions[index];
						var key = order[index];
						if (fn != kept[key]) {
							ensureKey(key);
							settleFunction(key, fn, kept[key], false, read, revision);
						}
					}
					for (index in (prefixLen + 1)...count) {
						var fn = functions[index], oldIdx = index - 1;
						var key = order[oldIdx];
						if (fn != kept[key]) {
							ensureKey(key);
							settleFunction(key, fn, kept[key], false, read, revision);
						}
					}
					changes[0] = revision;
					if (revision > maxChangedRevision)
						maxChangedRevision = revision;
					var grows = growth;
					if (grows != null)
						grows.joined.push(added);
					order.insert(prefixLen, addedKey);
					return;
				}
			} else if (midCur == 0 && midPrev == 1) {
				var removedKey = order[prefixLen];
				inline function ensureKey(k:Int):Void {
					if (k >= kept.length) {
						var named = compiler.ir.IrSymbol.functionKeysGiven(), length = named + (named >> 4);
						if (k >= length)
							length = k + 1;
						kept.resize(length);
						readMarks.extend(length);
						changes.extend(2 * length + 1);
					}
					if (read != null && k >= summaries.length)
						summaries.resize(kept.length);
				}
				for (index in 0...prefixLen) {
					var fn = functions[index];
					var key = order[index];
					if (fn != kept[key]) {
						ensureKey(key);
						settleFunction(key, fn, kept[key], false, read, revision);
					}
				}
				for (index in prefixLen...count) {
					var fn = functions[index], oldIdx = index + 1;
					var key = order[oldIdx];
					if (fn != kept[key]) {
						ensureKey(key);
						settleFunction(key, fn, kept[key], false, read, revision);
					}
				}
				changes[0] = revision;
				if (revision > maxChangedRevision)
					maxChangedRevision = revision;
				if (wasRead(removedKey, 3))
					growth = null;
				kept[removedKey] = null;
				if (removedKey < summaries.length)
					summaries[removedKey] = null;
				changes[2 * removedKey + 1] = revision;
				changes[2 * removedKey + 2] = revision;
				order.removeAt(prefixLen);
				return;
			}
		}
		if (!whole && prevCount == count) {
			inline function settleAt(index:Int):Void {
				var fn = functions[index];
				if (fn != kept[order[index]]) {
					var key = fn.symbol.functionKey();
					if (!whole && order[index] != key)
						whole = true;
					if (key >= kept.length) {
						var named = compiler.ir.IrSymbol.functionKeysGiven(), length = named + (named >> 4);
						if (key >= length)
							length = key + 1;
						kept.resize(length);
						readMarks.extend(length);
						changes.extend(2 * length + 1);
					}
					if (read != null && key >= summaries.length)
						summaries.resize(kept.length);
					var last = kept[key];
					if (last != fn && settleFunction(key, fn, last, false, read, revision))
						whole = true;
				}
			}
			if (changed != null) {
				settledByChanges++;
				for (index in changed)
					settleAt(index);
				// Checking reuse, every other position must hold the function it held (a walk that settles whole replaces the list).
				if (database.checkReuse && !whole)
					for (index in 0...count)
						if (functions[index] != kept[order[index]])
							throw new InternalError('--check-reuse: the walk $kindName settled by the changed positions, '
								+ 'but ${functions[index].name} at $index changed too');
			} else
				for (index in 0...count)
					settleAt(index);
		} else {
			for (index in 0...count) {
				var fn = functions[index], key = fn.symbol.functionKey();
				if (!membership && order[index] != key) {
					membership = true;
					if (!joins)
						whole = true;
				}
				if (key >= kept.length) {
					// As long as the names numbered, with a little room: half again would leave a third of each column empty.
					var named = compiler.ir.IrSymbol.functionKeysGiven(), length = named + (named >> 4);
					if (key >= length)
						length = key + 1;
					kept.resize(length);
					readMarks.extend(length);
					changes.extend(2 * length + 1);
				}
				if (read != null && key >= summaries.length)
					summaries.resize(kept.length);
				var last = kept[key];
				if (last == fn)
					continue;
				// A function new to the walk joins it (`settleMembership`) when the walk declares inert summaries.
				if (settleFunction(key, fn, last, joins, read, revision))
					whole = true;
			}
		}
		if (!whole && membership)
			whole = !settleMembership(program, functions, read, revision, methodAdded, methodRemoved);
		if (whole)
			changedIn = revision;
		if (!whole)
			return;
		changes[0] = revision;
		if (revision > maxChangedRevision)
			maxChangedRevision = revision;
		var now = new NarrowColumn();
		now.reserve(count + 16);
		for (fn in functions)
			now.push(fn.symbol.functionKey());
		var grows = growth;
		if (grows != null) {
			var held:Array<Int> = [];
			QueryRead.extend(held, kept.length);
			for (key in order)
				held[key] = 1;
			for (index in 0...count)
				if (held[now[index]] == 0)
					grows.joined.push(functions[index]);
		}
		// A function the program lost, in the old order and not in the new one, is let go.
		if (order.length > 0) {
			var lost:Array<Int> = [];
			QueryRead.extend(lost, kept.length);
			for (key in order)
				lost[key] = 1;
			for (key in now)
				lost[key] = 0;
			for (key in order)
				if (lost[key] != 0) {
					if (wasRead(key, 3))
						growth = null;
					kept[key] = null;
					if (key < summaries.length)
						summaries[key] = null;
					changes[2 * key + 1] = revision;
					changes[2 * key + 2] = revision;
				}
		}
		this.order = now;
		var distinct = true;
		for (index in 0...count)
			if (kept[now[index]] != functions[index]) {
				distinct = false;
				break;
			}
		if (!distinct)
			growth = null;
		distinctKeys = distinct;
	}

	/**
	 * Takes `fn`, whose key is `key`, in place of `last`, the function settled there before (null for one that joins), and stamps what
	 * it changes of what the walk read; whether that changes key 0 too.
	 */
	function settleFunction(key:Int, fn:IrFunction, last:Null<IrFunction>, joins:Bool, read:Null<(IrFunction) -> S>,
			revision:Int):Bool {
		var whole = last == null ? !joins : !IrWalkTables.sameRole(fn, last);
		if (last != null) {
			if (whole)
				growth = null;
			else if (!IrWalkTables.sameSignature(fn, last)) {
				stamp(2 * key + 2, revision);
				if (wasRead(key, 2))
					growth = null;
			}
		}
		// The summary is found before the function is kept: this walk's own, of the function it held, is not `fn`'s. A function
		// whose summary no walk read gets one only when a walk reads it (`summary`): nothing read the one it had.
		if (read != null) {
			var before = summaries[key];
			if (before == null && lookupSummary != null && last != null)
				before = lookupSummary(last);
			if (before == null) {
				stamp(2 * key + 1, revision);
				if (wasRead(key, 1))
					growth = null;
			} else {
				var now = read(fn);
				summaries[key] = now;
				if (mayChange(key, before, now)) {
					stamp(2 * key + 1, revision);
					var grows = growth, givers = followed, edges = edgesOf;
					if (grows != null && wasRead(key, 1)) {
						if (givers != null && edges != null && givers.keeps(key, edges(before), edges(now)))
							grows.changed.push(fn);
						else
							growth = null;
					}
				}
			}
		}
		functions[key] = fn;
		changedIn = revision;
		return whole;
	}

	inline function stamp(at:Int, revision:Int):Void {
		changes[at] = revision;
		if (revision > maxChangedRevision)
			maxChangedRevision = revision;
	}

	/** Whether the walk read any of `what` of the function with the key `key` (`readMarks`). */
	inline function wasRead(key:Int, what:Int):Bool
		return key < readMarks.length && readMarks[key] >> 2 == walks && readMarks[key] & what != 0;

	/**
	 * Takes the functions that joined or left the walk's `functions` since it was settled, each with a summary `inert` accepts, as
	 * changing only their own keys; false, and nothing taken, when one does not, when one is kept, exposed, serves an observed provider row or
	 * is named by a method, when the walk read the signature of one that left, or when the functions in both lists changed order.
	 * The read of the summary of one that left is dropped: without it the walk finds what it found with it.
	 */
	function settleMembership(program:IrProgram, functions:Array<IrFunction>, read:Null<(IrFunction) -> S>,
			revision:Int,
			methodAdded:Null<Array<{object:IrObject, method:IrObjectMethod}>>,
			methodRemoved:Null<Array<{object:IrObject, method:IrObjectMethod}>>):Bool {
		var inert = this.inert, tables = this.tables, kept = this.functions, before = order;
		if (inert == null || read == null || tables == null)
			return false;
		// The program's classes are the tables' (`settle`), so their method names are read once per tables.
		var methods:Null<Map<String, Bool>> = null;
		if (methodsPolicy == ReadsMethods) {
			methods = methodNames;
			if (methods == null || methodsOf != tables) {
				methods = [];
				for (object in program.objects)
					for (method in object.methods)
						methods.set(method.functionName.name, true);
				methodNames = methods;
				methodsOf = tables;
			}
		}
		var now = new NarrowColumn(),
			inBefore:Array<Int> = [],
			inNow:Array<Int> = [];
		now.reserve(functions.length);
		for (fn in functions)
			now.push(fn.symbol.functionKey());
		QueryRead.extend(inBefore, kept.length);
		QueryRead.extend(inNow, kept.length);
		for (key in before) {
			if (inBefore[key] != 0)
				return false;
			inBefore[key] = 1;
		}
		for (key in now) {
			if (inNow[key] != 0)
				return false;
			inNow[key] = 1;
		}
		// The functions both lists hold, in the same order.
		var left = 0, right = 0;
		while (true) {
			while (left < before.length && inNow[before[left]] == 0)
				left++;
			while (right < now.length && inBefore[now[right]] == 0)
				right++;
			if (left >= before.length || right >= now.length)
				break;
			if (before[left++] != now[right++])
				return false;
		}
		// Any function whose presence the walk looked up by name cannot join or leave without re-walking.
		for (key in presenceReads) {
			var wasIn = key < inBefore.length && inBefore[key] != 0,
				nowIn = key < inNow.length && inNow[key] != 0;
			if (wasIn != nowIn)
				return false;
		}
		inline function quiet(fn:IrFunction):Bool
			return fn.retention == Reachable && (providers == IgnoresProviders || fn.provides.match(None))
				&& (methods == null || !methods.exists(fn.name));
		var checkMethod = inertMethod,
			inertRemovedMethodKeys:Null<Map<Int, Bool>> = null;
		if (methodsPolicy == IgnoresInertMethods && methodRemoved != null && checkMethod != null) {
			for (entry in methodRemoved) {
				var key = entry.method.functionName.functionKey(),
					fn = key < kept.length ? kept[key] : null;
				if (fn != null && quiet(fn) && checkMethod(program, entry.object, fn)) {
					if (inertRemovedMethodKeys == null)
						inertRemovedMethodKeys = [];
					inertRemovedMethodKeys.set(key, true);
				}
			}
		}
		var signatureReads:Null<Map<Int, Bool>> = null, leavers:Array<Int> = [];
		for (key in before)
			if (inNow[key] == 0) {
				var last = kept[key];
				if (last == null || !quiet(last))
					return false;
				var summary = key < summaries.length ? summaries[key] : null;
				if (summary == null && lookupSummary != null)
					summary = lookupSummary(last);
				if (summary == null || !inert(summary))
					return false;
				if (signatureReads == null)
					signatureReads = [for (key in reads) if (key != 0 && (key - 1) & 1 == 1) key => true];
				if (signatureReads.exists(2 * key + 2)
					&& (inertRemovedMethodKeys == null || !inertRemovedMethodKeys.exists(key)))
					return false;
				leavers.push(key);
			}
		var joinerSummaries:Null<Map<Int, S>> = null;
		for (index in 0...now.length) {
			var key = now[index];
			if (inBefore[key] != 0)
				continue;
			var fn = functions[index];
			if (!quiet(fn))
				return false;
			var summary = read(fn);
			if (!inert(summary))
				return false;
			if (joinerSummaries == null)
				joinerSummaries = [];
			joinerSummaries.set(key, summary);
		}
		// When class method tables changed under `IgnoresInertMethods`, verify every added/removed method entry refers to an
		// inert function (and satisfies `inertMethod`, when declared).
		if (methodsPolicy == IgnoresInertMethods && (methodAdded != null || methodRemoved != null)) {
			var checkMethod = inertMethod;
			inline function inertByKey(key:Int, obj:IrObject, fn:Null<IrFunction>, isNew:Bool):Bool {
				if (fn == null || !quiet(fn))
					return false;
				var summary = isNew && joinerSummaries != null ? joinerSummaries.get(key) : null;
				if (summary == null && key < summaries.length)
					summary = summaries[key];
				if (summary == null && lookupSummary != null)
					summary = lookupSummary(fn);
				if (summary == null)
					summary = read(fn);
				if (!inert(summary))
					return false;
				return checkMethod == null || checkMethod(program, obj, fn);
			}
			if (methodAdded != null)
				for (entry in methodAdded) {
					var key = entry.method.functionName.functionKey(),
						fn = key < kept.length ? kept[key] : null;
					if (key >= inNow.length || inNow[key] == 0)
						return false;
					if (fn == null)
						for (candidate in functions)
							if (candidate.symbol.functionKey() == key) {
								fn = candidate;
								break;
							}
					if (!inertByKey(key, entry.object, fn, key >= inBefore.length || inBefore[key] == 0))
						return false;
				}
			if (methodRemoved != null)
				for (entry in methodRemoved) {
					var key = entry.method.functionName.functionKey(),
						fn = key < kept.length ? kept[key] : null;
					if (!inertByKey(key, entry.object, fn, false))
						return false;
				}
		}
		if (joinerSummaries != null)
			for (key => summary in joinerSummaries) {
				summaries[key] = summary;
				joinedReads.push(2 * key + 1);
				changes[2 * key + 1] = revision;
				changes[2 * key + 2] = revision;
			}
		if (leavers.length > 0) {
			var gone:Map<Int, Bool> = [];
			for (key in leavers) {
				kept[key] = null;
				summaries[key] = null;
				changes[2 * key + 1] = revision;
				changes[2 * key + 2] = revision;
				gone.set(2 * key + 1, true);
				gone.set(2 * key + 2, true);
			}
			var at = 0;
			for (key in reads)
				if (!gone.exists(key))
					reads[at++] = key;
			reads.resize(at);
		}
		if (revision > maxChangedRevision)
			maxChangedRevision = revision;
		order = now;
		var distinct = true;
		for (index in 0...now.length)
			if (kept[now[index]] != functions[index]) {
				distinct = false;
				break;
			}
		distinctKeys = distinct;
		changedIn = revision;
		joinedInert = true;
		return true;
	}

	/**
	 * Settles the walk's reads (`settle`), and returns the memo's result when none of what its walk read changed since, verified now;
	 * else null, and the caller walks between `begin` and `end`.
	 */
	public function kept(database:QueryDatabase, program:IrProgram, functions:Array<IrFunction>, given:Array<String>,
			givenTypes:Array<Int>, read:Null<(IrFunction) -> S>,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Null<R> {
		settle(database, program, functions, given, givenTypes, read, run);
		var known = result;
		if (known == null)
			return null;
		if (maxChangedRevision > verified)
			for (key in reads)
				if (changes[key] > verified)
					return grown(database, program);
		if (joinedInert && database.checkReuse && writeResult != null && table != null) {
			// The walk again, whose result `end` compares with the one held.
			heldAcrossJoins = known;
			return null;
		}
		// An arrival was absent when the walk recorded its reads. Its summary must stay inert
		// on subsequent edits, including after saving this result and restarting.
		for (key in joinedReads)
			reads.push(key);
		joinedReads.truncate(0);
		joinedInert = false;
		verified = database.revision;
		reader = null;
		return known;
	}

	/**
	 * The result of the walk gone on from where it ended, verified now, when the program only adds to what it read; else null. A walk
	 * that cannot go on says so before it follows anything, and its caller walks afresh.
	 */
	function grown(database:QueryDatabase, program:IrProgram):Null<R> {
		var grows = growth, more = goOn;
		growth = null;
		if (grows == null || more == null)
			return null;
		checking = database.checkReuse;
		recording = true;
		var value = more(program, grows);
		recording = false;
		if (value == null)
			return null;
		for (key in joinedReads)
			reads.push(key);
		joinedReads.truncate(0);
		joinedInert = false;
		growCount++;
		result = value;
		verified = database.revision;
		changedIn = verified;
		reader = null;
		return value;
	}

	/**
	 * Says that the walk under way reads nothing of a summary but its edges, `edgesOf`, and reads a function only once it is a root
	 * or an edge it followed goes to it. The walk notes each edge it follows in what this returns, so an edit that only gives edges it
	 * followed, and takes away none its function gave first (`IrEdgeGivers.hold`), leaves the memo as it is.
	 */
	public function followEdges(@:escaping edgesOf:(S) -> IrEdges):IrEdgeGivers {
		var made = new IrEdgeGivers();
		followed = made;
		this.edgesOf = edgesOf;
		return made;
	}

	/** Whether the walk may find something else when the function with the key `key` has the summary `now` in place of `before`. */
	function mayChange(key:Int, before:S, now:S):Bool {
		if (same(before, now))
			return false;
		var givers = followed, edges = edgesOf;
		if (givers == null || edges == null)
			return true;
		return !givers.hold(key, edges(before), edges(now));
	}

	/** The digest of `value` as `write` writes it to a store. */
	static function digestOf<R>(write:(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			value:R, table:compiler.ir.codec.IrFunctionTable):compiler.core.WideDigest {
		var output = compiler.query.QueryStore.QueryStoreWriter.digesting();
		write(value, table, output);
		return output.takeDigest();
	}

	static function sameDigests(left:compiler.core.WideDigest, right:compiler.core.WideDigest):Bool
		return left.first == right.first && left.second == right.second && left.third == right.third
			&& left.fourth == right.fourth;

	/** Whether `tables` have the digest `stored`. */
	static function sameDigest(stored:Null<std.bytes.Bytes>, tables:IrWalkTables):Bool
		return stored != null && stored.compare(tables.digest()) == 0;

	/** Starts a walk: the keys read until `end` are the memo's. */
	public function begin(database:QueryDatabase):Void {
		ensureLoaded();
		checking = database.checkReuse;
		walks++;
		joinedReads.truncate(0);
		joinedInert = false;
		reads.resize(0);
		reads.push(0);
		presenceReads.truncate(0);
		followed = null;
		goOn = null;
		recording = true;
	}

	/**
	 * Ends the walk `begin` started, with its result. `goOn` takes the walk on from there when a later program only adds to what it
	 * read (`IrWalkGrowth`); without it such a program is walked afresh.
	 */
	public function end(database:QueryDatabase, value:R, @:escaping ?goOn:(IrProgram, IrWalkGrowth) -> Null<R>):Void {
		this.goOn = goOn;
		var held = heldAcrossJoins, write = writeResult, table = this.table;
		heldAcrossJoins = null;
		if (held != null && write != null && table != null
			&& !sameDigests(digestOf(write, held, table), digestOf(write, value, table)))
			throw new InternalError('--check-reuse: the walk $kindName was held across functions that joined or left with summaries it'
				+ ' takes as inert, yet walking it again finds another result');
		if (held != null)
			checkedJoins++;
		result = value;
		verified = database.revision;
		changedIn = verified;
		recording = false;
		reader = null;
	}

	/** The summary this walk settled for `fn`, whose key is `key`, when it settled that object, else null. */
	public function settledSummary(key:Int, fn:IrFunction):Null<S> {
		ensureLoaded();
		return key < summaries.length && functions[key] == fn ? summaries[key] : null;
	}

	/**
	 * Those of `functions` this walk holds no summary of, whose bodies `summary` would read: what a caller reads ahead of a walk. A
	 * cache of the same summaries kept beside the walk is swept between builds, so reading ahead every function it no longer holds
	 * would decode the program for values `summary` never asks it for.
	 */
	public function unsummarized(functions:Array<IrFunction>):Array<IrFunction>
		return [for (fn in functions) if (settledSummary(fn.symbol.functionKey(), fn) == null) fn];

	/** The result of the last completed walk (before `end` replaces it), or null if none. */
	public function previousResult():Null<R> {
		ensureLoaded();
		return result;
	}

	/** Whether key 0 (tables, given arguments, roles, or non-inert membership) changed since the last verified walk. */
	public function wholeChanged():Bool {
		ensureLoaded();
		return changes.length == 0 || changes[0] > verified;
	}

	/** Whether the function with key `key` changed its summary or signature since the last verified walk. */
	public function functionChanged(key:Int):Bool {
		ensureLoaded();
		var slot = 2 * key + 1;
		return slot >= changes.length || changes[slot] > verified
			|| (slot + 1 < changes.length && changes[slot + 1] > verified);
	}

	/** Whether the function with key `key` changed its signature since the last verified walk. */
	public function signatureChanged(key:Int):Bool {
		ensureLoaded();
		var slot = 2 * key + 2;
		return slot >= changes.length || changes[slot] > verified;
	}

	/** The summary of `fn`, one of the functions settled, recorded as a read of the walk under way. */
	public function summary(fn:IrFunction):S {
		ensureLoaded();
		var key = settledKey(fn, "summary"), known = key < summaries.length ? summaries[key] : null, read = reader;
		if (known == null) {
			if (read == null || key >= summaries.length)
				throw new InternalError('the walk $kindName reads the summary of ${fn.name}, which it settled without one');
			summaries[key] = known = read(fn);
		} else if (checking && read != null && !same(known, read(fn)))
			throw new InternalError('--check-reuse: the walk $kindName reused a summary of ${fn.name} that differs from its instructions');
		if (recording && readMarks[key] & 1 == 0) {
			readMarks[key] |= 1;
			reads.push(2 * key + 1);
		}
		return known;
	}

	/** The function settled last with the name `symbol`, if there is one. */
	public function functionOf(symbol:compiler.ir.IrSymbol):Null<IrFunction> {
		var key = symbol.functionKey();
		return key < functions.length ? functions[key] : null;
	}

	/** Records that the walk under way reads the types of the arguments and result of `fn`, one of the functions settled. */
	public function signature(fn:IrFunction):Void {
		ensureLoaded();
		var key = settledKey(fn, "signature");
		if (recording && readMarks[key] & 2 == 0) {
			readMarks[key] |= 2;
			reads.push(2 * key + 2);
		}
	}

	/**
	 * Records that the walk under way checked whether a function named `name` is present in its settled functions. If that
	 * function later joins or leaves the walk's input, `settleMembership` declines to hold the memo.
	 */
	public function presence(name:String):Void {
		if (!recording)
			return;
		var key = compiler.ir.IrSymbol.of(name).functionKey();
		if (presenceMarks.length > 0) {
			if (key >= presenceMarks.length)
				QueryRead.extend(presenceMarks, key + 1 + (key >> 2));
			if (presenceMarks[key] != walks) {
				presenceMarks[key] = walks;
				presenceReads.push(key);
			}
			return;
		}
		var sparse = presenceSparse;
		if (sparse == null || presenceSparseWalk != walks) {
			sparse = new Map<Int, Int>();
			presenceSparse = sparse;
			presenceSparseWalk = walks;
			presenceSparseCount = 0;
		}
		if (!sparse.exists(key)) {
			presenceSparseCount++;
			if (presenceSparseCount > 1024 && presenceSparseCount * 16 > key) {
				var maxKey = key;
				for (existing in sparse.keys())
					if (existing > maxKey)
						maxKey = existing;
				QueryRead.extend(presenceMarks, maxKey + 1 + (maxKey >> 2));
				for (existing in sparse.keys())
					presenceMarks[existing] = walks;
				presenceMarks[key] = walks;
				presenceSparse = null;
				presenceSparseWalk = 0;
				presenceSparseCount = 0;
				presenceReads.push(key);
				return;
			}
			sparse.set(key, walks);
			presenceReads.push(key);
		}
	}

	/** The key of `fn`, which the walk must have settled as that object; a walk reads its `what` (`summary`, `signature`). */
	function settledKey(fn:IrFunction, what:String):Int {
		var key = fn.symbol.functionKey();
		if (key >= functions.length || functions[key] != fn)
			throw new InternalError('the walk $kindName reads the $what of ${fn.name}, which it did not settle');
		if (recording && readMarks[key] >> 2 != walks)
			readMarks[key] = walks << 2;
		return key;
	}

	override public function changedAt(database:QueryDatabase, key:Int):Int {
		ensureLoaded();
		return key < changes.length ? changes[key] : database.revision;
	}

	override public function describe(key:Int):String
		return kindName + "(" + (key == 0 ? "program" : (key & 1 == 1 ? "summary of " : "signature of ")
			+ compiler.ir.IrSymbol.ofFunctionKey((key - 1) >> 1).name) + ")";

	override function changedSince(since:Int):Bool
		return pendingDatabase == null && table != null && changedIn > since;

	/**
	 * Writes the memo: whether there is one, then the digest of its tables, what it was given, its functions in order (each by its
	 * version, with its summary when it has one), its reads by their places in that order, and its result.
	 */
	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {
		var table = this.table, writeSummary = this.writeSummary, writeResult = this.writeResult, known = result;
		if (table == null || writeResult == null)
			return;
		var tables = this.tables, digest = tables != null ? tables.digest() : storedTables;
		if (known == null || digest == null) {
			output.int(0);
			return;
		}
		output.int(1);
		output.bytes(digest);
		output.int(given.length);
		for (name in given)
			output.text(name);
		output.int(givenTypes.length);
		for (id in givenTypes)
			output.int(table.typeIndex(IrTypeIds.type(id)));
		var places:Array<Int> = [];
		QueryRead.extend(places, functions.length);
		output.int(order.length);
		for (index in 0...order.length) {
			var key = order[index], fn = functions[key];
			if (fn == null)
				throw new InternalError('the walk $kindName writes a function it did not settle');
			places[key] = index;
			table.version(fn.version, output);
			if (writeSummary != null) {
				var summary = key < summaries.length ? summaries[key] : null;
				output.int(summary == null ? 0 : 1);
				if (summary != null)
					writeSummary(summary, table, output);
			}
		}
		output.int(reads.length);
		for (read in reads)
			output.int(read == 0 ? 0 : 2 * places[(read - 1) >> 1] + ((read - 1) & 1) + 1);
		output.int(presenceReads.length);
		for (key in presenceReads)
			output.text(compiler.ir.IrSymbol.ofFunctionKey(key).name);
		writeResult(known, table, output);
	}

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void
		loadedMemosAt = input.tell();

	/** Takes the memo a segment wrote; one naming a function the store does not hold is no memo. */
	override function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {
		var table = this.table, readSummary = this.readSummary, readResult = this.readResult;
		if (table == null || readResult == null)
			throw new InternalError('query kind $kindName is not persisted');
		input.seek(loadedMemosAt);
		clear();
		if (input.int() == 0)
			return;
		var digest = input.bytes(),
			given = [for (_ in 0...input.int()) input.text()],
			givenTypes = [for (_ in 0...input.int()) IrTypeIds.id(table.typeAt(input.int()))],
			count = input.int(),
			loadedList:Array<Null<IrFunction>> = [],
			loadedSummaries:Array<Null<S>> = [],
			valid = true,
			maxKey = -1;
		loadedList.resize(count);
		order.resize(count);
		if (readSummary != null)
			loadedSummaries.resize(count);
		for (index in 0...count) {
			var fn = table.loadedFunction(input);
			if (fn == null)
				valid = false;
			else {
				loadedList[index] = fn;
				var key = fn.symbol.functionKey();
				order[index] = key;
				if (key > maxKey)
					maxKey = key;
			}
			if (readSummary != null)
				loadedSummaries[index] = input.int() == 0 ? null : readSummary(table, input);
		}
		var readCount = input.int();
		if (valid) {
			reads.resize(readCount);
			for (i in 0...readCount) {
				var place = input.int();
				reads[i] = place == 0 ? 0 : 2 * order[(place - 1) >> 1] + ((place - 1) & 1) + 1;
			}
		} else {
			for (_ in 0...readCount)
				input.int();
		}
		var presenceCount = input.int();
		if (valid) {
			presenceReads.resize(presenceCount);
			for (i in 0...presenceCount)
				presenceReads[i] = compiler.ir.IrSymbol.of(input.text()).functionKey();
		} else {
			for (_ in 0...presenceCount)
				input.text();
		}
		var value = readResult(table, input);
		if (!valid) {
			order = new NarrowColumn();
			reads.resize(0);
			presenceReads.truncate(0);
			return;
		}
		var named = compiler.ir.IrSymbol.functionKeysGiven(), length = named + (named >> 4);
		if (maxKey >= length)
			length = maxKey + 1;
		functions.resize(length);
		if (readSummary != null)
			summaries.resize(length);
		readMarks.extend(length);
		changes.extend(2 * length + 1);
		var distinct = true;
		for (index in 0...count) {
			var key = order[index], fn:IrFunction = cast loadedList[index];
			if (functions[key] != null)
				distinct = false;
			functions[key] = fn;
			if (readSummary != null)
				summaries[key] = loadedSummaries[index];
		}
		distinctKeys = distinct;
		settledRun = 0;
		maxChangedRevision = 0;
		storedTables = digest;
		this.given = given;
		this.givenTypes = givenTypes;
		// Its reads changed at revision 0, before every change a build stamps (`settle`), and it was verified then.
		result = value;
	}

	public function clear():Void {
		cancelPendingLoad();
		settled = true;
		storedTables = null;
		changedIn = 0;
		tables = null;
		given = [];
		givenTypes = [];
		order = new NarrowColumn();
		distinctKeys = false;
		settledRun = 0;
		functions = new IrFunctionList();
		summaries = [];
		summariesRoom = 0;
		maxChangedRevision = 0;
		readMarks = new NarrowColumn();
		joinedReads.truncate(0);
		presenceReads.truncate(0);
		presenceMarks = [];
		presenceSparse = null;
		presenceSparseWalk = 0;
		presenceSparseCount = 0;
		result = null;
		followed = null;
		goOn = null;
		growth = null;
		reader = null;
		reads.resize(0);
		verified = 0;
		changes.resize(1);
		changes[0] = 0;
	}
}

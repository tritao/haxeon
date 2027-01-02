package compiler.ir.reuse;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.pipeline.IrFunctionPass.IrFactSource;
import compiler.query.NarrowColumn;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;

/**
 * What the per-function stages read about the program besides the function they rewrite, as one kind of the session's query
 * database: a fact is a stage's space (`run`), a kind the stage defines and a key ("callee `f` returns the constant true", "`T` is
 * a value object"), interned to a dense id, and its value is a number the stage computes from its whole-program step
 * (`IrFactSource.fact`). A rewrite reads it through the database (`IrFactReader.read`), so the memo of what the stage made of a
 * function holds while every fact it read has the value it read (docs/design/QUERY_ENGINE.md, the stage driver).
 *
 * A fact is computed at most once per run of its stage, when a rewrite first reads it or a verification first reaches it, and
 * changes when its value does: the engine's change revisions are what the prints of the facts were. A compile that keeps no session
 * reads its facts without a database, computed once per run all the same.
 *
 * A fact no build read since the last sweep is dropped, and its id given to the next new fact, which counts as changed when first
 * computed, so a memo that read the old fact does not hold over the new one.
 *
 * A fact worked out from the objects it looked up and nothing else (`IrFactSource.readsObjectsAlone`) keeps their names
 * (`objectsRead`). A run that brings the facts its memos read (`markReaders`) then leaves such a fact as it is while each name
 * still names the object it did, so an edit that adds or changes a class works out again the facts that read that class.
 */
class IrStageFacts extends QueryKindBase {
	/** A value never equal to itself: a fact the stage cannot state per key, so every memo that read it is computed again. */
	public static inline final UNKNOWN = -0x7fffffff;

	/** The mark of a memo that read more than facts, which a run always verifies (`IrFactVisits`). */
	public static inline final ALWAYS_VISITED = -1;

	/** The mark of a memo whose reads are registered and that no fact it read marked since (`IrFactVisits`); 0 for one whose reads are not. */
	public static inline final UNMARKED = -2;

	/** The id of the fact of each space, kind and key (`run`, `id`), but those of a space not indexed (`spaceIndexed`). */
	var idsByKey = new IrFactIndex();

	/** By fact `idsByKey` has, the symbol of its key. */
	final symbols = new NarrowColumn();

	final spaces:SymbolMap<Int> = new SymbolMap();
	final spaceNames:Array<String> = [];
	final spaceSymbols:Array<SymbolId> = [];

	/**
	 * By space, the stage that computes its facts in the run under way, and the run. The sources go at the end of a build (`sweep`):
	 * a pass holds whole-program tables of its build, which nothing reads once the build is done.
	 */
	final sources:Array<Null<IrFactSource>> = [];

	final runs:Array<Int> = [];

	/** By fact: its space (-1 for a dropped fact), kind, key and value, and the run of its space it was computed in. */
	final spaceOf = new NarrowColumn();

	final kinds = new NarrowColumn();
	final keys:Array<String> = [];
	final values = new NarrowColumn();
	final computedIn = new NarrowColumn();

	/** The revision of the database each space's run started in, and the run's before it. */
	final runRevisions:Array<Int> = [];

	final previousRuns:Array<Int> = [];

	/** By space, its facts, whether `idsByKey` has them, the last build it short-circuited `markReaders`, and whether any fact returned `UNKNOWN`. */
	final spaceFacts:Array<NarrowColumn> = [];

	final spaceIndexed:Array<Bool> = [];
	final spaceUnchangedBuild:Array<Int> = [];
	final spaceHasUnknown:Array<Bool> = [];

	/**
	 * By fact, the slots of its stage's kind whose memos read it (`addReader`): a list of edges from `readerHead` (the edge plus one,
	 * 0 for none) through `edgeNext`. A run that finds the fact changed marks them (`markReaders`) and drops the list, which the
	 * keys computed again give again; a reader computed again while the fact held adds its edge again, so the lists are compacted,
	 * without repeats and without slots whose memo is gone, once they outgrow what they held after the last compaction.
	 */
	final readerHead = new NarrowColumn();

	var edgeReader = new NarrowColumn();
	var edgeNext = new NarrowColumn();
	var edgesKept = 0;

	/**
	 * Whether `edgeReader` may hold dropped, duplicate or swept reader edges. False during a cold build's first pass over every
	 * stage (every edge pushed is live and unique), so `markReaders` does not compact 100%-live lists repeatedly on build 1.
	 */
	var readersDirty = false;

	/** By space, the memos whose keys read its facts (`markReaders`). */
	final readerKinds:Array<Null<IrFactReaders>> = [];

	/**
	 * By fact, the names of the objects its value was worked out from, for one worked out from them alone
	 * (`IrFactSource.readsObjectsAlone`); null for any other fact, and past the end for one made since.
	 */
	final objectsRead:Array<Null<Array<SymbolId>>> = [];

	/** The one list for each name a fact read alone: most facts read one object, many facts the same one. */
	final readAlone:SymbolMap<Array<SymbolId>> = new SymbolMap();

	/** Where the source's table records the lookups of the fact being worked out, and the table while it does. */
	var lookedUp:Map<String, Bool> = [];

	var recording:Null<compiler.ir.IrObjectTable> = null;

	/**
	 * By space, the table its facts were last brought or held against, and the run that did. Each fact of the space with readers
	 * has, from then on, the value that table gives it.
	 */
	final spaceObjects:Array<Null<compiler.ir.IrObjectTable>> = [];

	final spaceObjectsRun:Array<Int> = [];

	/** By space, its run before the one under way, 0 for none. */
	final runsBefore:Array<Int> = [];

	final free:Array<Int> = [];

	/** What the store's last segment lacks of the facts' names (`save`). */
	final storedKeys = new compiler.query.StoredKeys();

	var lastRun = 0;

	/** The last revision a fact was read or verified at: a sweep leaves the kind alone when no build used it since. */
	var usedAt = 0;

	/**
	 * Incremental live/read counts for `sweep`: `liveCount` tracks facts with `spaceOf[id] >= 0`; `readCount` tracks live
	 * facts whose `verifiedAt[id] >= readBuildRevision` when `readCountExact` holds, avoiding an O(N) sweep scan on warm builds.
	 */
	var liveCount = 0;

	var readBuildRevision = 0;
	var readCount = 0;
	var readCountExact = true;
	var maxVerifiedLoaded = 0;

	/**
	 * The numbers `intern` gave texts, and a store the prints of answers (`IrFactPrints`): a fact whose value is a whole-program
	 * choice the stage spells out takes the text's number.
	 */
	final interned = new compiler.query.DigestNumbers();

	/** Where a text or an answer to be numbered is written. */
	final printed = new compiler.ir.codec.DigestOutput();

	var pendingInterned:Null<Array<{reader:compiler.query.QueryStore.QueryStoreReader, at:Int}>> = null;

	var lastInterned = 0;

	/**
	 * Persisted (ADR 0025, the step 3 plan's slice 3.3): a fact by its space, kind and key, its value with the revision it changed
	 * at, and the texts numbered (`intern`), so a value that is a text's number names the same text in the process that loads it.
	 * After a load a fact is computed again when first read, and keeps the revision it changed at while its value is the stored one,
	 * so the memos that read it hold.
	 */
	/** The functions of the session's query store, which a fact whose value is a version is written by; null without a session. */
	final table:Null<compiler.ir.codec.IrFunctionTable>;

	/** By fact, whether its value is a function's version (`IrFactSource.functionValue`). */
	final versionValued:Array<Bool> = [];

	/** The facts of a session, persisted with its query store's `table`; without one, facts a compile reads once. */
	public function new(?table:compiler.ir.codec.IrFunctionTable) {
		super("ir-stage-facts");
		this.table = table;
		if (table != null)
			keyIdentity = compiler.query.QueryStore.QueryKeyIdentity.unnamed();
	}

	override function supportsLazyLoad():Bool
		return true;

	override function releaseScratch():Void {
		super.releaseScratch();
		spaceOf.narrow();
		kinds.narrow();
		values.narrow();
		computedIn.narrow();
		readerHead.narrow();
		idsByKey.narrow();
		symbols.narrow();
		interned.keepCold();
		for (facts in spaceFacts)
			facts.narrow();
		edgeReader.settle();
		edgeNext.settle();
		if (!compiler.core.Maps.isEmpty(lookedUp))
			lookedUp = [];
	}

	override public function memoryUsage():compiler.query.QueryMemoryClass.QueryKindMemory {
		var spaceFactBytes = 0;
		for (list in spaceFacts)
			spaceFactBytes += list.bytes();
		var bytes = spaceOf.bytes() + kinds.bytes() + values.bytes() + computedIn.bytes() + verifiedAt.bytes()
			+ changes.bytes() + readerHead.bytes() + edgeReader.bytes() + edgeNext.bytes() + idsByKey.bytes()
			+ symbols.bytes()
			+ spaceFactBytes + free.length * 4
			+ (keys.length + objectsRead.length) * 8 + versionValued.length;
		var scratch = recordedScratchBytes() + compiler.core.Maps.size(lookedUp) * 24;
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: keys.length,
			liveEntries: liveCount,
			estimatedBytes: bytes,
			historyBytes: 0,
			scratchBytes: scratch
		};
	}

	override function keysFollowEarlierSegments():Bool
		return true;

	override function requiredTable():Null<compiler.query.QueryStore.QueryObjectTable>
		return table;

	/** The space of `stage`, made the first time it is named. */
	function spaceFor(stage:String):Int {
		var stageId = SymbolTable.intern(stage);
		var known = spaces.get(stageId);
		if (known != null)
			return known;
		var space = spaceNames.length;
		spaceNames.push(stage);
		spaceSymbols.push(stageId);
		sources.push(null);
		runs.push(0);
		runRevisions.push(0);
		previousRuns.push(0);
		spaceFacts.push(new NarrowColumn());
		spaceIndexed.push(true);
		spaceUnchangedBuild.push(0);
		spaceHasUnknown.push(false);
		readerKinds.push(null);
		spaceObjects.push(null);
		spaceObjectsRun.push(0);
		runsBefore.push(0);
		spaces.set(stageId, space);
		return space;
	}

	/**
	 * Starts a run of `stage`, whose facts `source` computes from here on: each is computed again when next read. Returns the
	 * stage's space. A stage that runs again in the revision it ran in starts a revision of its own, so what the earlier run's
	 * facts verified does not hold over this run's.
	 */
	public function run(database:Null<QueryDatabase>, stage:String, source:IrFactSource):Int {
		ensureLoaded();
		var space = spaceFor(stage);
		// A fact that threw while it was worked out left its table recording: the build it failed is over.
		var left = recording;
		if (left != null) {
			left.consulted = null;
			recording = null;
		}
		sources[space] = source;
		source.space = space;
		runsBefore[space] = runs[space];
		runs[space] = ++lastRun;
		if (database != null) {
			previousRuns[space] = runRevisions[space];
			if (runRevisions[space] == database.revision)
				database.advance();
			runRevisions[space] = database.revision;
		}
		return space;
	}

	/** The kind of fact `id`. */
	public inline function kindOf(id:Int):Int
		return kinds[id];

	/** The id of the fact `key` of `kind` in `space`, or `-1` if no such fact has been registered yet. */
	public function idIfKnown(space:Int, kind:Int, key:String):Int {
		var sym = SymbolTable.known(key);
		if (sym.isNone() && !key.isEmpty())
			return -1;
		return idIfKnownBySymbol(space, kind, sym);
	}

	/** The id of the fact `sym` of `kind` in `space`, or `-1` if no such fact has been registered yet. */
	public function idIfKnownBySymbol(space:Int, kind:Int, sym:SymbolId):Int {
		ensureLoaded();
		if (space < 0 || space >= spaceFacts.length)
			return -1;
		if (!spaceIndexed[space])
			ensureSpaceIndexed(space);
		return known(space, kind, sym);
	}

	/** The id of the fact whose key is `sym`, of `kind` in `space`, as `idsByKey` has it; -1 for none. */
	function known(space:Int, kind:Int, sym:SymbolId):Int {
		var place = idsByKey.first(space, kind, sym);
		while (true) {
			var id = idsByKey.at(place);
			if (id < 0 || (symbols[id] == sym.toInt() && kinds[id] == kind && spaceOf[id] == space))
				return id;
			place = idsByKey.after(place);
		}
	}

	inline function addToIndex(space:Int, kind:Int, sym:SymbolId, id:Int):Void {
		symbols[id] = sym.toInt();
		idsByKey.add(space, kind, sym, id);
	}

	/** Puts every fact of an indexed space in a new index: after some were dropped, or when the one there is full. */
	function indexAgain():Void {
		idsByKey = new IrFactIndex(liveCount);
		for (space in 0...spaceFacts.length)
			if (spaceIndexed[space])
				for (id in spaceFacts[space])
					if (spaceOf[id] == space)
						addToIndex(space, kinds[id], SymbolTable.intern(keys[id]), id);
	}

	/** The id of the fact `key` of `kind` in `space`, made the first time it is named. */
	public function id(space:Int, kind:Int, key:String):Int {
		ensureLoaded();
		return rawId(space, kind, key);
	}

	/** The id of the fact `sym` of `kind` in `space`, made the first time it is named (zero string hashing). */
	public function idBySymbol(space:Int, kind:Int, sym:SymbolId):Int {
		ensureLoaded();
		return rawIdBySymbol(space, kind, sym, sym.name());
	}

	function ensureSpaceIndexed(space:Int):Void {
		if (spaceIndexed[space])
			return;
		spaceIndexed[space] = true;
		if (idsByKey.isFull(spaceFacts[space].length)) {
			indexAgain();
			return;
		}
		for (id in spaceFacts[space])
			if (spaceOf[id] == space)
				addToIndex(space, kinds[id], SymbolTable.intern(keys[id]), id);
	}

	inline function rawId(space:Int, kind:Int, key:String):Int
		return rawIdBySymbol(space, kind, SymbolTable.intern(key), key);

	function rawIdBySymbol(space:Int, kind:Int, sym:SymbolId, given:String):Int {
		// The symbol table's own text of the key: each caller makes one of its own.
		var key = sym.isNone() ? given : sym.name();
		if (!spaceIndexed[space])
			ensureSpaceIndexed(space);
		var known = this.known(space, kind, sym);
		if (known >= 0)
			return known;
		var made = free.pop();
		if (made == null) {
			made = keys.length;
			spaceOf.push(space);
			kinds.push(kind);
			keys.push(key);
			values.push(0);
			computedIn.push(0);
			readerHead.push(0);
			versionValued.push(false);
			if (made >= verifiedAt.length) {
				// Lengthened by half again: a build that names many new facts must not copy the columns once per fact.
				var length = made + 1 + (made >> 1);
				verifiedAt.extend(length);
				changes.extend(length);
			}
		} else {
			spaceOf[made] = space;
			kinds[made] = kind;
			keys[made] = key;
			values[made] = 0;
			computedIn[made] = 0;
			versionValued[made] = false;
			verifiedAt[made] = 0;
			changes[made] = 0;
			readerHead[made] = 0;
			noteObjectsRead(made, null);
			storedKeys.note(made);
		}
		spaceFacts[space].push(made);
		liveCount++;
		if (idsByKey.isFull(1))
			indexAgain();
		else
			addToIndex(space, kind, sym, made);
		return made;
	}

	/** The value of fact `id` in its space's run, recorded as a read of the query being computed, if any. */
	public function read(database:Null<QueryDatabase>, id:Int):Int {
		ensureLoaded();
		if (database == null) {
			if (computedIn[id] != runs[spaceOf[id]])
				compute(id, 0);
			return values[id];
		}
		database.record(this, id);
		bring(database, id);
		return values[id];
	}

	override public function changedAt(database:QueryDatabase, key:Int):Int {
		ensureLoaded();
		if (key >= spaceOf.length || spaceOf[key] < 0)
			return database.revision;
		// A dropped fact's id is given to the next one made (`id`), which can be of a stage this build has not come to. The memo that
		// read the dropped fact does not hold; one that read this fact is of that stage or a later one, and is checked after it ran.
		if (sources[spaceOf[key]] == null)
			return database.revision;
		bring(database, key);
		return changes[key];
	}

	/** Brings fact `id` up to date: computed once per run of its space, changed when its value is not the one kept. */
	inline function bring(database:QueryDatabase, id:Int):Void {
		var revision = database.revision;
		usedAt = revision;
		var buildRev = database.buildRevision;
		if (buildRev != readBuildRevision) {
			readBuildRevision = buildRev;
			readCount = 0;
			readCountExact = buildRev > maxVerifiedLoaded;
		}
		if (verifiedAt[id] != revision || computedIn[id] != runs[spaceOf[id]])
			compute(id, revision);
	}

	function compute(id:Int, revision:Int):Void {
		var space = spaceOf[id], source = sources[space];
		if (source == null)
			throw new compiler.core.InternalError("fact " + describe(id) + " is read before its stage ran");
		var known = verifiedAt[id] != 0 || changes[id] != 0;
		source.valueNamesFunction = false;
		// A session's fact worked out from the objects it looks up keeps their names. A compile without a session reads it once.
		var table = revision != 0 && source.readsObjectsAlone(kinds[id]) ? source.factObjects() : null, value:Int;
		if (table == null) {
			value = source.factOf(id, kinds[id], keys[id], known, values[id]);
			noteObjectsRead(id, null);
		} else {
			var outer = table.consulted;
			lookedUp.clear();
			recording = table;
			table.consulted = lookedUp;
			value = source.factOf(id, kinds[id], keys[id], known, values[id]);
			table.consulted = outer;
			recording = null;
			var names:Array<SymbolId> = [for (name in lookedUp.keys()) SymbolTable.intern(name)];
			if (outer != null)
				for (name in lookedUp.keys())
					outer.set(name, true);
			if (names.length == 1) {
				var shared = readAlone.get(names[0]);
				if (shared == null)
					readAlone.set(names[0], names);
				else
					names = shared;
			}
			// A fact that looked nothing up in the table has no object to be held by.
			noteObjectsRead(id, names.length == 0 ? null : names);
		}
		var wasVersion = versionValued[id];
		computedIn[id] = runs[space];
		versionValued[id] = source.valueNamesFunction;
		if (value == UNKNOWN)
			spaceHasUnknown[space] = true;
		if (!known || value != values[id] || wasVersion != source.valueNamesFunction || value == UNKNOWN) {
			values[id] = value;
			changes[id] = revision;
		}
		if (readCountExact && revision >= readBuildRevision && verifiedAt[id] < readBuildRevision
			&& spaceUnchangedBuild[space] != readBuildRevision)
			readCount++;
		verifiedAt[id] = revision;
	}

	/** The revision the run of `space` before the one under way started in, 0 for none. */
	public inline function previousRun(space:Int):Int {
		ensureLoaded();
		return previousRuns[space];
	}

	/** The run of `space` under way (`run`), a number no other run of any space has. */
	public inline function runOf(space:Int):Int {
		ensureLoaded();
		return runs[space];
	}

	/** Marks facts in stage `stage` live for `sweep` by stage name, when that space exists. */
	public function markStageLive(database:QueryDatabase, stage:String):Void {
		ensureLoaded();
		var stageId = SymbolTable.known(stage);
		if (stageId.isNone() && !stage.isEmpty())
			return;
		var space = spaces.get(stageId);
		if (space != null)
			markSpaceLive(database, space);
	}

	/** Marks facts in `space` live for `sweep` in this build when a fast path proves its facts held without re-reading. */
	public function markSpaceLive(database:QueryDatabase, space:Int):Void {
		ensureLoaded();
		if (space < 0 || space >= spaceFacts.length)
			return;
		var revision = database.revision;
		usedAt = revision;
		var buildRev = database.buildRevision;
		if (buildRev != readBuildRevision) {
			readBuildRevision = buildRev;
			readCount = 0;
			readCountExact = buildRev > maxVerifiedLoaded;
		}
		if (!spaceHasUnknown[space]) {
			spaceUnchangedBuild[space] = buildRev;
		} else {
			readCountExact = false;
			for (id in spaceFacts[space])
				if (values[id] != UNKNOWN)
					verifiedAt[id] = revision;
		}
	}

	/** Records that the memo in `slot` of the kind of the stage whose space has fact `id` read it (`markReaders`). */
	public function addReader(id:Int, slot:Int):Void {
		ensureLoaded();
		var head = readerHead[id];
		if (head != 0 && edgeReader[head - 1] == slot)
			return;
		if (edgeReader.length == 0 && spaceOf.length >= 1024) {
			var hint = spaceOf.length * 8;
			if (hint > 262144)
				hint = 262144;
			edgeReader.reserve(hint);
			edgeNext.reserve(hint);
		}
		edgeReader.push(slot);
		edgeNext.push(head - 1);
		readerHead[id] = edgeReader.length;
	}

	/**
	 * O(1) fast path for `markReaders` when the stage's whole-program facts are proven unchanged since its previous run:
	 * keeps `readerKinds[space]` up to date and records the space as live for `sweep` without re-evaluating every fact.
	 */
	public function markReadersUnchanged(database:QueryDatabase, space:Int, stage:IrFactReaders):Bool {
		ensureLoaded();
		if (spaceHasUnknown[space])
			return markReaders(database, space, stage);
		readerKinds[space] = stage;
		if (runsBefore[space] != 0)
			readersDirty = true;
		var revision = database.revision;
		usedAt = revision;
		var buildRev = database.buildRevision;
		if (buildRev != readBuildRevision) {
			readBuildRevision = buildRev;
			readCount = 0;
			readCountExact = buildRev > maxVerifiedLoaded;
		}
		spaceUnchangedBuild[space] = buildRev;
		heldAgainst(space);
		return false;
	}

	inline function noteObjectsRead(id:Int, names:Null<Array<SymbolId>>):Void {
		if (id < objectsRead.length)
			objectsRead[id] = names;
		else if (names != null) {
			while (objectsRead.length < id)
				objectsRead.push(null);
			objectsRead.push(names);
		}
	}

	/** Records that every fact of `space` with readers has the value the table of the run under way gives it. */
	inline function heldAgainst(space:Int):Void {
		var source = sources[space];
		spaceObjects[space] = source == null ? null : source.factObjects();
		spaceObjectsRun[space] = runs[space];
	}

	/**
	 * Whether fact `id` has the value this run would work out: it was worked out from objects alone, and none of their names is
	 * in `changed`, the names another object answers to than in the run its space last held its facts against.
	 */
	function holdsByObjects(id:Int, source:IrFactSource, changed:SymbolMap<Bool>):Bool {
		var names = id < objectsRead.length ? objectsRead[id] : null;
		if (names == null || values[id] == UNKNOWN || (verifiedAt[id] == 0 && changes[id] == 0)
			|| !source.readsObjectsAlone(kinds[id]))
			return false;
		for (name in names)
			if (changed.exists(name))
				return false;
		return true;
	}

	/**
	 * Brings every fact of `space` that a memo of `stage` read up to date, at the start of the space's run, and marks the readers of
	 * each that changed (`IrFactReaders.changed`): the keys of `stage` whose memos may not hold, which the run verifies, while
	 * it takes the others as they are. A fact worked out from objects alone is left as it is when they are the ones it read
	 * (`holdsByObjects`), where the space's last run brought or held its facts too; a build that checks its reuse works it out
	 * all the same and compares.
	 */
	public function markReaders(database:QueryDatabase, space:Int, stage:IrFactReaders):Bool {
		ensureLoaded();
		readerKinds[space] = stage;
		var revision = database.revision, run = runs[space], marked = false;
		var source = sources[space], table = source == null ? null : source.factObjects(), last = spaceObjects[space];
		var changed = (source != null && table != null && last != null && runsBefore[space] != 0
			&& spaceObjectsRun[space] == runsBefore[space]) ? table.changedSince(last) : null;
		for (id in spaceFacts[space]) {
			var head = readerHead[id];
			if (head == 0)
				continue;
			if (source != null && changed != null && holdsByObjects(id, source, changed)) {
				if (!database.checkReuse) {
					hold(database, id);
					continue;
				}
				var held = values[id];
				bring(database, id);
				if (values[id] != held)
					throw new compiler.core.InternalError("--check-reuse: fact " + describe(id)
						+ " read none of the objects that changed, but is no longer what it was");
				continue;
			}
			bring(database, id);
			if (changes[id] != revision)
				continue;
			readerHead[id] = 0;
			var edge = head - 1;
			while (edge >= 0) {
				stage.changed(edgeReader[edge], run);
				marked = true;
				edge = edgeNext[edge];
			}
		}
		if (marked || runsBefore[space] != 0)
			readersDirty = true;
		if (!readersDirty)
			edgesKept = edgeReader.length;
		else if (edgeReader.length > 2 * edgesKept + 65536)
			compactReaders();
		heldAgainst(space);
		return marked;
	}

	/** Takes fact `id` as brought up to date in its space's run without working it out: its value is the one the run would give. */
	function hold(database:QueryDatabase, id:Int):Void {
		var revision = database.revision, space = spaceOf[id];
		usedAt = revision;
		var buildRev = database.buildRevision;
		if (buildRev != readBuildRevision) {
			readBuildRevision = buildRev;
			readCount = 0;
			readCountExact = buildRev > maxVerifiedLoaded;
		}
		computedIn[id] = runs[space];
		if (readCountExact && revision >= readBuildRevision && verifiedAt[id] < readBuildRevision
			&& spaceUnchangedBuild[space] != readBuildRevision)
			readCount++;
		verifiedAt[id] = revision;
	}

	function compactReaders():Void {
		var readers = new NarrowColumn(), next = new NarrowColumn(), seen:Array<Int> = [];
		for (id in 0...readerHead.length) {
			var edge = readerHead[id] - 1, head = 0, space = spaceOf[id], stage = space < 0 ? null : readerKinds[space];
			while (edge >= 0) {
				var slot = edgeReader[edge];
				if (slot >= seen.length)
					QueryRead.extend(seen, slot + 1 + (slot >> 1));
				if (seen[slot] != id + 1 && stage != null && stage.holds(slot)) {
					seen[slot] = id + 1;
					readers.push(slot);
					next.push(head - 1);
					head = readers.length;
				}
				edge = edgeNext[edge];
			}
			readerHead[id] = head;
		}
		edgeReader = readers;
		edgeNext = next;
		edgesKept = readers.length;
		readersDirty = false;
	}

	/** Lets go of the stages that computed this build's facts (`IrStageMemos.onRollback`) so failed builds retain no passes. */
	public function clearSources():Void
		for (space in 0...sources.length)
			sources[space] = null;

	/** Drops every reader, for a compile that keeps no session (`IrStageMemos.clear`). */
	public function clearReaders():Void {
		if (pendingDatabase != null)
			return;
		for (id in 0...readerHead.length)
			readerHead[id] = 0;
		edgeReader = new NarrowColumn();
		edgeNext = new NarrowColumn();
		edgesKept = 0;
		readersDirty = false;
		for (space in 0...readerKinds.length)
			readerKinds[space] = null;
	}

	/** By stage `SymbolId`, what prints its facts' answers when a store writes them (`printWith`). */
	final printers:SymbolMap<IrFactPrints> = new SymbolMap();

	/**
	 * Has a store write the facts of `stage` as the interned prints of their answers (`IrFactPrints`): a stage whose fact values are
	 * numbers of its own, which keep while the answer it compares in place is the same, so they mean nothing to another process.
	 * Loaded, a fact's value is that print, which the stage compares the answer it gets with while it has none of its own.
	 */
	public function printWith(stage:String, prints:IrFactPrints):Void
		printers.set(SymbolTable.intern(stage), prints);

	function ensureInternedLoaded():Void {
		var pending = pendingInterned;
		if (pending == null)
			return;
		pendingInterned = null;
		for (batch in pending) {
			var reader = batch.reader, saved = reader.tell();
			reader.seek(batch.at);
			interned.read(reader);
			reader.seek(saved);
		}
	}

	/** A number for `text`, the same every time it is asked for in the session and different for another text. */
	public function intern(text:String):Int {
		printed.reset();
		printed.text(text);
		return internPrinted();
	}

	/** A number for `tag` and `bytes`, the same every time it is asked for in the session and across restarts. */
	public function internBytes(tag:String, bytes:std.bytes.Bytes):Int {
		printed.reset();
		printed.text(tag);
		printed.writeBytes(bytes, 0, bytes.length);
		return internPrinted();
	}

	/** The number of what `printed` was written, given now when it has none. */
	function internPrinted():Int {
		ensureLoaded();
		ensureInternedLoaded();
		var digest = printed.finish(), known = interned.get(digest);
		if (known != 0)
			return known;
		var made = ++lastInterned;
		interned.set(digest, made);
		return made;
	}

	/**
	 * The value of fact `id`, of `kind`, which a store gave as the print of its answer, `last`: the same when the answer `prints` now
	 * holds for it prints the same, else another.
	 */
	public function settlePrinted(prints:IrFactPrints, id:Int, kind:Int, last:Int):Int {
		ensureLoaded();
		ensureInternedLoaded();
		printed.reset();
		return prints.printOf(id, kind, printed) && interned.get(printed.finish()) == last ? last : last + 1;
	}

	/** The numbers `intern` gave that a segment holds: those above it are written by the next. */
	var internedSaved = 0;

	override function changedSince(since:Int):Bool {
		if (pendingDatabase != null)
			return false;
		if (lastInterned > internedSaved)
			return true;
		for (id in 0...spaceOf.length)
			if (spaceOf[id] >= 0 && changes[id] > since)
				return true;
		return false;
	}

	/**
	 * Writes the facts' names (`StoredKeys`), then the facts that changed after revision `since` with their values, then the texts numbered since
	 * the last segment (all of them for a whole store, `since` 0).
	 */
	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {
		var table = this.table;
		if (keyIdentity == null || table == null)
			return;
		// Local space table: each stage name is written once per section and referenced by dense section-local index.
		output.int(spaceNames.length);
		for (name in spaceNames)
			output.text(name);
		if (since == 0 || !storedKeys.writeChanges(output, spaceOf.length, id -> writeName(id, output))) {
			output.int(compiler.query.QueryStoreFormat.QueryStoreFormat.KEYS_SPARSE);
			output.int(spaceOf.length);
			for (id in 0...spaceOf.length)
				writeName(id, output);
			storedKeys.wrote(spaceOf.length);
		}
		var written = [for (id in 0...spaceOf.length) if (spaceOf[id] >= 0 && changes[id] > since) id];
		output.int(written.length);
		for (id in written) {
			output.int(id);
			output.int(verifiedAt[id]);
			output.int(changes[id]);
			output.int(versionValued[id] ? 1 : 0);
			if (versionValued[id])
				table.version(values[id], output);
			else
				output.int(storedValue(id));
		}
		ensureInternedLoaded();
		output.int(lastInterned);
		interned.write(output, since == 0 ? 0 : internedSaved);
		internedSaved = lastInterned;
	}

	/** Writes the space, the kind and the key of fact `id`, or that it was dropped. */
	function writeName(id:Int, output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.flag(spaceOf[id] >= 0);
		if (spaceOf[id] < 0)
			return;
		output.int(spaceOf[id]);
		output.int(kinds[id]);
		output.text(keys[id]);
	}

	/**
	 * The value a store holds for fact `id`: its print, interned, for a stage that prints its facts (`printWith`) and has an answer
	 * for it, else its value (a print already, for a fact loaded and not read since).
	 */
	function storedValue(id:Int):Int {
		var prints = printers.get(spaceSymbols[spaceOf[id]]);
		printed.reset();
		return prints != null && prints.printOf(id, kinds[id], printed) ? internPrinted() : values[id];
	}

	/** By the fact the segment being loaded held, its id in this process; -1 for one not loaded. */
	var loadedIds:Array<Int> = [];

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void {
		if (keyIdentity == null)
			throw new compiler.core.InternalError("query kind " + kindName + " is not persisted");
		var spaceCount = input.int();
		if (spaceCount < 0 || spaceCount > QueryRead.KEY_MASK + 1)
			throw new compiler.core.InternalError("invalid fact space count in query store");
		var loadedSpaces = [for (_ in 0...spaceCount) spaceFor(input.text())];
		var form = input.int(), count = input.int();
		if (count < 0 || count > QueryRead.KEY_MASK + 1)
			throw new compiler.core.InternalError("invalid fact count in query store");
		if (count > verifiedAt.length) {
			verifiedAt.extend(count);
			changes.extend(count);
		}
		function space():Int {
			var index = input.int();
			if (index < 0 || index >= loadedSpaces.length)
				throw new compiler.core.InternalError("invalid fact key in query store");
			return loadedSpaces[index];
		}
		if (form == compiler.query.QueryStoreFormat.QueryStoreFormat.KEYS_CHANGED) {
			loadedIds = compiler.query.StoredKeys.readChanges(input, loadedIds, count, () -> {
				var of = space(), kind = input.count();
				rawId(of, kind, input.text());
			});
			loadedMemosAt = input.tell();
			return;
		}
		var result:Array<Int> = [];
		result.resize(count);
		if (keys.length == 0 && free.length == 0) {
			// The first segment's facts take the ids they had, so the next segment this process writes has few to name.
			spaceOf.reserve(count);
			kinds.reserve(count);
			keys.reserve(count);
			values.reserve(count);
			computedIn.reserve(count);
			readerHead.reserve(count);
			versionValued.reserve(count);
			for (loaded in loadedSpaces)
				spaceIndexed[loaded] = false;
			for (id in 0...count) {
				var held = input.flag(), of = held ? space() : -1;
				spaceOf.push(of);
				kinds.push(held ? input.count() : 0);
				keys.push(held ? input.text() : "");
				values.push(0);
				computedIn.push(0);
				readerHead.push(0);
				versionValued.push(false);
				result[id] = held ? id : -1;
				if (held) {
					spaceFacts[of].push(id);
					liveCount++;
				} else
					free.push(id);
			}
		} else
			for (id in 0...count)
				if (input.flag()) {
					var of = space(), kind = input.count();
					result[id] = rawId(of, kind, input.text());
				} else
					result[id] = -1;
		loadedIds = result;
		loadedMemosAt = input.tell();
	}

	override function captureKeyState():compiler.query.QueryKind.QueryKeyState
		return new compiler.query.QueryKind.QueryKeyState(loadedIds, loadedMemosAt, [], 0);

	override function restoreKeyState(state:compiler.query.QueryKind.QueryKeyState):Void {
		loadedIds = state.keys;
		loadedMemosAt = state.memosAt;
	}

	override function loadedRead(saved:Int):Int
		return saved < loadedIds.length ? loadedIds[saved] : -1;

	override function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {
		var table = this.table;
		if (table == null)
			throw new compiler.core.InternalError("stage facts without a session are not persisted");
		input.seek(loadedMemosAt);
		for (_ in 0...input.int()) {
			var id = loadedRead(input.int()),
				verified = input.int(),
				changed = input.int(),
				isVersion = input.int() != 0;
			// A version names a function of the process that wrote it: the loaded function's, or 0 for one the store lacks.
			var value = isVersion ? table.loadedVersion(input) : input.int();
			if (id < 0)
				continue;
			verifiedAt[id] = verified;
			if (verified > maxVerifiedLoaded)
				maxVerifiedLoaded = verified;
			if (readBuildRevision > 0 && verified >= readBuildRevision)
				readCountExact = false;
			changes[id] = changed;
			values[id] = value;
			if (value == UNKNOWN)
				spaceHasUnknown[spaceOf[id]] = true;
			versionValued[id] = isVersion;
			computedIn[id] = 0;
		}
		var last = input.int(), pending = pendingInterned;
		if (pending == null)
			pendingInterned = pending = [];
		pending.push({reader: input, at: input.tell()});
		if (last > lastInterned)
			lastInterned = last;
		internedSaved = lastInterned;
	}

	override function finishLoad():Void
		storedKeys.follow(loadedIds, spaceOf.length, id -> spaceOf[id] >= 0);

	override function endSegment():Void
		loadedIds = [];

	override public function describe(key:Int):String {
		ensureLoaded();
		return (key >= spaceOf.length
			|| spaceOf[key] < 0) ? "a dropped fact" : spaceNames[spaceOf[key]] + " " + kinds[key] + " "
			+ keys[key];
	}

	/**
	 * Lets go of the stages that computed this build's facts, then drops the facts no build read since `since`, when they outnumber
	 * those read, and the interned texts no fact kept has as its value. The facts of a stage that did not run since count as read: a
	 * build that had nothing for it to do says nothing about them, and its memos still hold by them.
	 */
	override public function sweep(since:Int):Int {
		for (space in 0...sources.length)
			sources[space] = null;
		if (usedAt < since)
			return 0;
		// Facts are dropped once those the build did not read are many: a sweep walks every fact and every interned text.
		var live:Int, read:Int;
		if (readCountExact && since == readBuildRevision) {
			live = liveCount;
			read = readCount;
			for (space in 0...spaceUnchangedBuild.length)
				if (keepsSpace(space, since))
					read += spaceFacts[space].length;
		} else {
			live = 0;
			read = 0;
			for (id in 0...spaceOf.length) {
				var space = spaceOf[id];
				if (space >= 0) {
					live++;
					if (verifiedAt[id] >= since || keepsSpace(space, since))
						read++;
				}
			}
		}
		if (live - read <= read + 1024)
			return 0;
		return dropAllBut(id -> verifiedAt[id] >= since || keepsSpace(spaceOf[id], since));
	}

	/** A fact no memo reads is worked out by the stage that next asks for it. */
	override function forgetUnread(database:QueryDatabase):Void {
		var read = std.bytes.Bytes.alloc(spaceOf.length);
		database.eachReadOf(this, id -> read.set(id, 1));
		dropAllBut(id -> read.get(id) != 0);
	}

	/** Drops the facts `keeps` does not accept, with the texts only they name; returns how many. */
	function dropAllBut(keeps:(Int) -> Bool):Int {
		var dropped = 0, kept:Map<Int, Bool> = [];
		for (id in 0...spaceOf.length) {
			var space = spaceOf[id];
			if (space < 0)
				continue;
			if (keeps(id)) {
				kept.set(values[id], true);
				continue;
			}
			var prints = printers.get(spaceSymbols[space]);
			if (prints != null)
				prints.dropAnswer(id, kinds[id]);
			spaceOf[id] = -1;
			readerHead[id] = 0;
			keys[id] = "";
			verifiedAt[id] = 0;
			noteObjectsRead(id, null);
			free.push(id);
			storedKeys.note(id);
			dropped++;
		}
		if (dropped > 0) {
			liveCount -= dropped;
			for (facts in spaceFacts)
				facts.resize(0);
			for (id in 0...spaceOf.length)
				if (spaceOf[id] >= 0)
					spaceFacts[spaceOf[id]].push(id);
			indexAgain();
			compactReaders();
			ensureInternedLoaded();
			interned.retain(number -> kept.exists(number));
		}
		return dropped;
	}

	/** Whether every fact of `space` is kept: its stage did not run since `since`, or ran and proved them unchanged. */
	inline function keepsSpace(space:Int, since:Int):Bool
		return runRevisions[space] < since || spaceUnchangedBuild[space] >= since;
}

/**
 * The ids of facts by space, kind and key: one table for them all, open addressed, which holds an id and no key, as the facts'
 * columns have it. A reader takes the ids from `first` through `after` until one is the fact it looks for or -1.
 */
private class IrFactIndex {
	static inline final LEAST = 64;

	/** By place, an id plus one, 0 for none; as many as a power of two. */
	final places = new NarrowColumn();

	final mask:Int;
	var used = 0;

	/** An index with room for `count` facts and an eighth more. */
	public function new(count = 0) {
		var size = LEAST;
		while (size - (size >> 2) < count + (count >> 3))
			size <<= 1;
		mask = size - 1;
		places.resize(size);
	}

	public inline function isFull(more:Int):Bool
		return used + more > places.length - (places.length >> 2);

	public inline function first(space:Int, kind:Int, sym:SymbolId):Int {
		var hash = (sym.toInt() ^ (space << 20) ^ (kind << 28)) * 0x9E3779B1;
		return (hash ^ hash >>> 15) & mask;
	}

	public inline function after(place:Int):Int
		return place + 1 & mask;

	public inline function at(place:Int):Int
		return places[place] - 1;

	public function add(space:Int, kind:Int, sym:SymbolId, id:Int):Void {
		var place = first(space, kind, sym);
		while (places[place] != 0)
			place = after(place);
		places[place] = id + 1;
		used++;
	}

	public function narrow():Void
		places.narrow();

	public inline function bytes():Int
		return places.bytes();
}

/** The memos of a kind whose keys read a space's facts, which `IrStageFacts.markReaders` marks. */
interface IrFactReaders {
	/** Marks the memo in `slot` as one that read a fact that changed in `run`. */
	function changed(slot:Int, run:Int):Void;

	/** Whether the kind holds a memo in `slot`. */
	function holds(slot:Int):Bool;
}

/**
 * Which memos of `kind` read a fact that changed (`IrStageFacts.markReaders`): by slot, the run that found one, `IrStageFacts.UNMARKED` for
 * none, or `IrStageFacts.ALWAYS_VISITED` for a memo that read more than facts. A key whose memo was verified in its stage's last run and is `unchanged` is taken as it is,
 * so a held key costs no verification of each fact it read.
 *
 * A mark reaches only a memo whose reads this process registered (`readersOf`): one it computed, or one it loaded from a query
 * store and then verified fact by fact (`verified`). A loaded memo has registered none, so it is `unchanged` for no run until a
 * verification registers them: else a fact it read could change in the next build and leave it unmarked.
 *
 * Shares one class across value types to match `ComputedQueryKind`.
 */
class IrFactVisits<V> implements IrFactReaders {
	final kind:compiler.query.ComputedQueryKind<V>;

	var visit = new NarrowColumn();

	/** Whether any slot in this stage read a query kind other than `IrStageFacts` (`ALWAYS_VISITED`). */
	public var hasAlwaysVisited(default, null):Bool = false;

	/** Holds the marks in as few bytes as they fit, between builds. */
	public inline function narrow():Void
		visit.narrow();

	public function new(kind:compiler.query.ComputedQueryKind<V>)
		this.kind = kind;

	public inline function changed(slot:Int, run:Int):Void
		if (slot < visit.length && visit[slot] != IrStageFacts.ALWAYS_VISITED)
			visit[slot] = run;

	public inline function holds(slot:Int):Bool
		return kind.verifiedIn(slot) != 0;

	/**
	 * Whether the memo in `slot` read facts alone, registered in this process (`readersOf`), and none of them changed since: in `run`,
	 * which marks the readers of what changed, or in an earlier run, whose mark stays until the memo is verified again.
	 */
	public inline function unchanged(slot:Int, run:Int):Bool
		return slot < visit.length && visit[slot] == IrStageFacts.UNMARKED;

	/**
	 * Registers the reads of the memo in `slot`, which `current` verified, when this process has not (`readersOf`): a memo loaded
	 * from a query store, or one a mark reached, which `unchanged` holds again only once they are.
	 */
	public inline function verified(slot:Int, facts:IrStageFacts):Void
		if (slot >= visit.length
			|| (visit[slot] != IrStageFacts.UNMARKED && visit[slot] != IrStageFacts.ALWAYS_VISITED))
			readersOf(slot, facts);

	/** Records, of the memo in `slot` just computed or verified, that it read each fact it read (`IrStageFacts.addReader`). */
	public function readersOf(slot:Int, facts:IrStageFacts):Void {
		var only = true, index = facts.index;
		for (position in 0...kind.readsMade(slot)) {
			var read = kind.readMade(slot, position);
			if (QueryRead.kind(read) == index)
				facts.addReader(QueryRead.key(read), slot);
			else
				only = false;
		}
		if (slot >= visit.length)
			visit.extend(kind.capacity() > slot ? kind.capacity() : slot + 1);
		if (!only)
			hasAlwaysVisited = true;
		visit[slot] = only ? IrStageFacts.UNMARKED : IrStageFacts.ALWAYS_VISITED;
	}

	/** Forgets every mark, with the memos (`IrStageMemos.clear`). */
	public function clear():Void {
		visit = new NarrowColumn();
		hasAlwaysVisited = false;
	}
}

/**
 * What prints a stage's facts as a store writes them (`IrStageFacts.printWith`): the answer each was last worked out from, written
 * the same for two answers exactly when the stage finds them the same, or stricter.
 */
interface IrFactPrints {
	/** Prints the answer fact `id`, of `kind`, was last worked out from to `output`; false when it has none in this process. */
	function printOf(id:Int, kind:Int, output:compiler.ir.codec.DigestOutput):Bool;

	/** Release the answer before the fact's id can be reused by a different kind. */
	function dropAnswer(id:Int, kind:Int):Void;
}

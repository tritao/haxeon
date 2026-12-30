package compiler.query;

import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;
import compiler.query.QueryMemoryClass.QueryKindMemory;

/** One kind in an independent snapshot. A projection uses the same wire format as the full kind. */
typedef QuerySnapshotSection = {
	final kind:QueryKindBase;
	final ?write:(compiler.query.QueryStore.QueryStoreWriter) -> Void;
}

/**
 * A session's query results (ADR 0003 decision 1, `docs/design/QUERY_ENGINE.md`). Inputs are set from outside; derived
 * queries are computed on demand, recording every query they read. At a new revision a result is reused when nothing it
 * read has changed, without computing it again; and a recomputed result equal to the old one keeps its revision, so its
 * readers are reused too.
 *
 * A stage that computes outside the database (the typer, which types units in its own order) records what it reads the same
 * way, in a frame of its own (`beginRecording`), and keeps the reads with its result (`RecordedQueryKind`). Those results are
 * written in a transaction: a build that is taken commits them (`commit`), and a state the session returns to rolls back what
 * was written after it (`rollBack`).
 */
class QueryDatabase {
	/** Starts at 1 and advances when an input changes and when a build begins (`newRevision`). */
	public var revision(default, null) = 1;

	/** The revision at which an input last changed: what a whole result reused across builds is current with. */
	public var inputRevision(default, null) = 1;

	/** The revision the build in progress started (`newRevision`): what a build used was verified at it or later (`sweep`). */
	public var buildRevision(default, null) = 1;

	/**
	 * Check mode (ADR 0003 decision 10): every reused result is computed again and must be equal. Each build states it as it
	 * starts (`newRevision`), from its compile options, as a session's options can change between its builds.
	 */
	public var checkReuse(default, null) = false;

	/**
	 * Whether every stage recorded all it read: false once one records only part (`recordsPartialReads`), for good, as the memos it
	 * made stay. A store is not written from such a database (`save`): a later build would verify those memos against reads they
	 * do not hold and keep results it should compute again, with nothing to show for it (ADR 0025 decision 5).
	 */
	public var readsComplete(default, null) = true;

	/** Says that a stage records only part of what it reads, as a compile that keeps no results does (`DeclarationReads.unitsOnly`). */
	public function recordsPartialReads():Void
		readsComplete = false;

	/** How many derived results were computed since the database was made; reuses and check mode do not count. */
	public var computations(default, null) = 0;

	/** The last commit (`commit`), which a state taken from a build keeps to return to (`rollBack`). */
	public var lastCommit(default, null) = 0;

	/** The oldest commit `rollBack` can return to (`keepRollbackTo`). */
	var rollbackFloor = 0;

	/** By commit, the revision it was made at: what was computed after it was computed over results a rollback to it undoes. */
	final commitRevisions:Array<Int> = [0];

	@:allow(compiler.query)
	final kinds:Array<QueryKindBase> = [];

	/** The names of `kinds`, each a kind's own: a store keeps a kind's memos under its name. */
	final kindNames:Map<String, Bool> = [];

	/** The tables of objects the persisted kinds' values hold, each object written once per store (`QueryObjectTable`). */
	final tables:Array<compiler.query.QueryStore.QueryObjectTable> = [];

	/** Segments of a loaded store held while any persisted kind's load is deferred. */
	var loadedSegments:Array<LoadedSegment> = [];
	var loadedIndependent:Bool = false;

	/**
	 * With several independent segments loaded, a revision after every one their memos were made at: what a value two of them
	 * disagree on changed at, so that every memo that read it is made again (`ComputedQueryKind.loadMemos`). 0 otherwise.
	 */
	@:allow(compiler.query)
	var disagreedAt = 0;

	/** Kinds participating in the current deferred store load, to clean up segment key maps once all finish. */
	var segmentKinds:Array<QueryKindBase> = [];

	/** How many persisted kinds still have a deferred load pending. */
	var pendingLazyCount = 0;

	/** How many object tables in `tables` have been loaded across all segments of the current store. */
	var tablesLoadedCount = 0;

	/**
	 * The queries being computed or verified, innermost last, `FRAME` Ints each: the query (kind index and key; -1 and -1 for a
	 * stage's frame), where its reads start in `reads` (-1 for a verification, which records nothing), its stamp, with which it
	 * marks the keys it recorded (`QueryKindBase.firstRecord`), and `marks` when it began. Ints, not an object or an array per
	 * frame: a computation allocates nothing for its frame, and an element of an array of arrays is checked on each read.
	 */
	final frames:Array<Int> = [];

	static inline final FRAME = 5;

	/** The reads of the frames on the stack (`QueryRead`), each recording frame's after those of the frames below it. */
	@:allow(compiler.query)
	final reads:Array<Int> = [];

	var lastStamp = 0;

	/** How many reads were recorded since the database was made. */
	var marks = 0;

	public function new() {}

	public function register<K:QueryKindBase>(kind:K, ?memoryClass:QueryMemoryClass):K {
		if (kindNames.exists(kind.kindName))
			throw new compiler.core.InternalError("two query kinds are named " + kind.kindName);
		kindNames.set(kind.kindName, true);
		if (memoryClass != null)
			kind.setMemoryClass(memoryClass);
		kind.register(kinds.length);
		kinds.push(kind);
		return kind;
	}

	/**
	 * Releases build-local scratch buffers across the database and every registered kind between requests.
	 * Safe only when no recording frame is open (`frames.length == 0`).
	 */
	public function releaseScratch():Void {
		if (frames.length != 0)
			return;
		reads.truncate(0);
		lastStamp = 0;
		for (kind in kinds)
			kind.releaseScratch();
	}

	/** Estimated scratch bytes currently retained by the database stack itself (`frames`, `reads`). */
	public function databaseScratchBytes():Int
		return (frames.length + reads.length) * 4;

	/** Per-kind memory report across all registered kinds in registration order. */
	public function memoryByKind():Array<QueryKindMemory>
		return [for (kind in kinds) kind.memoryUsage()];

	/** Every registered kind in registration order, for the census that releases them one at a time. */
	public function registeredKinds():std.collections.ReadonlyArray<QueryKindBase>
		return kinds;

	/** Names of any registered kinds whose `QueryMemoryClass` has not been explicitly declared. */
	public function undeclaredMemoryKinds():Array<String>
		return [for (kind in kinds) if (!kind.memoryClassDeclared) kind.kindName];

	/** Adds a table of objects the persisted kinds' codecs write by number. */
	public function registerTable<T:compiler.query.QueryStore.QueryObjectTable>(table:T):T {
		for (known in tables)
			if (known.name == table.name)
				throw new compiler.core.InternalError("two query object tables are named " + table.name);
		tables.push(table);
		return table;
	}

	/** The value of `kind` at `key`, recorded as a read of the query being computed, if any. */
	public inline function get<V>(kind:QueryKind<V>, key:Int):V
		return kind.get(this, key);

	/** Sets an input; a value with a different digest starts a new revision. */
	public inline function set<V>(kind:QueryKind<V>, key:Int, value:V):Void
		kind.set(this, key, value);

	/** Removes an input; one that was set starts a new revision. */
	public inline function remove<V>(kind:QueryKind<V>, key:Int):Void
		kind.remove(this, key);

	/**
	 * Starts a revision of its own, for a build that checks its reuse or not (`checkReuse`): what changes from here on changes
	 * after everything recorded before. A build that stopped on an error left its stage's frames open; they are dropped, with
	 * what they read.
	 */
	public function newRevision(checkReuse:Bool):Int {
		this.checkReuse = checkReuse;
		frames.truncate(0);
		reads.truncate(0);
		buildRevision = ++revision;
		return revision;
	}

	/** Takes the results the build in progress wrote: they stay unless a rollback returns before the commit this returns. */
	public function commit():Int {
		lastCommit++;
		commitRevisions.push(revision);
		for (kind in kinds)
			kind.commitWrites(lastCommit);
		return lastCommit;
	}

	/**
	 * Returns the written results to what commit `commit` left: the commits after it, and the writes of a build no commit took,
	 * are undone. Anything found for the revision was found over the results that are undone, so a rollback that undoes one starts a
	 * revision, before undoing: what it undoes changed at it (`RecordedQueryKind.undoAfter`). A result undone takes back the revision
	 * it changed at, older than what was computed over the undone one, so what was computed after the commit is dropped too:
	 * verified against the older revision, it would hold.
	 */
	public function rollBack(commit:Int, discardUncommitted:Bool = false):Bool {
		if (commit < rollbackFloor)
			throw new compiler.core.InternalError("query results cannot return to commit " + commit + ", before "
				+ rollbackFloor);
		var undoes = false, since = commitRevisions[commit];
		for (kind in kinds)
			if (kind.undoesResultsAfter(commit)) {
				undoes = true;
				break;
			}
		if (!undoes && commit == lastCommit && buildRevision <= since)
			return false;
		if (undoes)
			revision++;
		var droppedComputed = false;
		for (kind in kinds) {
			kind.undoAfter(commit);
			if (kind.forgetStateAfter(since))
				droppedComputed = true;
		}
		if (undoes || discardUncommitted) {
			for (kind in kinds)
				if (!kind.holdsMemoNames() && kind.forgetComputedAfter(since))
					droppedComputed = true;
			if (undoes || droppedComputed)
				for (kind in kinds)
					if (kind.holdsMemoNames())
						kind.forgetComputedAfter(since);
		}
		buildRevision = since;
		return true;
	}

	/** Keeps what returns to commit `commit` or a later one (`rollBack`), and forgets what returns before it. */
	public function keepRollbackTo(commit:Int):Void {
		rollbackFloor = commit;
		for (kind in kinds)
			kind.forgetUndo(commit);
	}

	/**
	 * Drops the computed results the build in progress did not use, of the kinds it used: call it once a build has brought up to
	 * date everything it keeps. Returns how many.
	 */
	public function sweep():Int {
		var dropped = 0;
		for (kind in kinds)
			dropped += kind.sweep(buildRevision);
		return dropped;
	}

	/** Segment byte buffers loaded into this database, kept so `close()` can unmap them deterministically. */
	var mappedSegments:Array<std.bytes.Bytes> = [];

	/** The project store revision a delta can extend, or zero when a whole save is required. */
	public var savedAt(default, null) = 0;

	/**
	 * Whether a segment written now (`save`, not `whole`) would hold a memo the store lacks: a build that only verified what the
	 * store holds, though it moved the revision, leaves nothing to write.
	 */
	public function changedSinceSave():Bool
		return changedKinds().length > 0;

	/** The persisted kinds a segment written now would hold memos of (`changedSinceSave`). */
	public function changedKinds():Array<String>
		return [for (kind in kinds) if (kind.persists() && kind.changedSince(savedAt)) kind.kindName];

	/**
	 * Writes a segment of the store (ADR 0025): the revisions, the store's identity (`identity`, what a store is a store of: the
	 * compiler build and the configuration), then each persisted kind (`QueryKindBase.persists`) by name, with every key it holds
	 * a memo for and the memos computed or changed since the last segment, or all of them when `whole` (a store made of one
	 * segment, which replaces the segments before it). Between builds only: a frame still open would leave reads no memo holds.
	 */
	public function save(identity:String, whole:Bool):compiler.query.QueryStore.QueryStoreSegment {
		var output = new compiler.query.QueryStore.QueryStoreWriter();
		write(output, identity, whole);
		var segment = output.finish([revision, inputRevision]);
		savedAt = revision;
		return segment;
	}

	/**
	 * Export the supplied kinds and their object tables. Include the kinds that resolve their reads.
	 * A whole write resets shared object numbering and consumes dirty
	 * markers, so even a failed export invalidates the baseline for the project's next delta.
	 */
	public function snapshot(identity:String,
			sections:Array<QuerySnapshotSection>):compiler.query.QueryStore.QueryStoreSegment {
		var output = new compiler.query.QueryStore.QueryStoreWriter();
		write(output, identity, true, sections);
		return output.finish([revision, inputRevision]);
	}

	/** Writes a segment as `save` does, to `output` as it is written, so that the segment is never held whole. */
	public function stream(identity:String, whole:Bool, output:compiler.query.QueryStore.QueryStoreOutput):Void {
		var writer = compiler.query.QueryStore.QueryStoreWriter.streaming(output);
		write(writer, identity, whole);
		writer.finishStream([revision, inputRevision]);
		savedAt = revision;
	}

	/**
	 * Lets go of what no memo reads (`QueryKindBase.forgetUnread`), for a process about to write its last store, whole, and end:
	 * the names of what left the program, whose numbers a running session keeps, stay behind with the process. Everything the
	 * store holds is loaded first, as a memo not loaded has reads too.
	 */
	public function forgetUnread():Void {
		if (frames.length > 0)
			throw new compiler.core.InternalError("a query database is compacted between builds");
		flushLazyLoads();
		for (kind in kinds)
			kind.forgetUnread(this);
	}

	/** Gives `visit` the key of every read of `kind` that a memo or a result of the database holds, as often as it is held. */
	public function eachReadOf(kind:QueryKindBase, visit:(Int) -> Void):Void {
		var index = kind.index;
		for (reader in kinds)
			reader.eachRead(read -> if (QueryKind.QueryRead.kind(read) == index) visit(QueryKind.QueryRead.key(read)));
	}

	/** Write the body. Only a completed project save establishes a new baseline. */
	function write(output:compiler.query.QueryStore.QueryStoreWriter, identity:String, whole:Bool,
			?sections:Array<QuerySnapshotSection>):Void {
		if (frames.length > 0)
			throw new compiler.core.InternalError("a query store is written between builds");
		if (!readsComplete)
			throw new compiler.core.InternalError("a query store is not written from a database whose reads are partial");
		if (!whole && savedAt == 0)
			throw new compiler.core.InternalError("a query store delta requires a saved baseline");
		flushLazyLoads();
		var persisted = sections == null
			? [for (kind in kinds) if (kind.persists()) kind] : [for (section in sections) section.kind],
			since = whole ? 0 : savedAt;
		savedAt = 0;
		if (whole)
			for (table in tables)
				table.restart();
		output.text(identity);
		output.int(persisted.length);
		for (i in 0...persisted.length) {
			var kind = persisted[i];
			output.text(kind.kindName);
			output.int(kind.index);
			var start = output.beginSection();
			var project = sections == null ? null : sections[i].write;
			if (project == null)
				kind.save(output, since);
			else
				project(output);
			output.endSection(start);
		}
		// After the kinds: their values number the objects they hold. A load reads the tables before the memos.
		output.int(tables.length);
		for (table in tables) {
			output.text(table.name);
			table.save(output);
		}
	}

	/**
	 * Loads a store's segments, oldest first, into this database, which has registered its kinds and computed nothing yet: each
	 * persisted kind takes the memos the segments hold for it, a later segment's in place of an earlier one's, and the revisions
	 * go on from the last segment's. A memo that read a kind this process does not persist, or a key it does not have, never
	 * holds, as nothing would say whether what it read changed; a computed kind keeps its value for early cutoff
	 * (`ComputedQueryKind`). Returns false, loading nothing, when a segment is not a store of this
	 * version or of `identity`, or the segments are not in order.
	 */
	public function load(identity:String, segments:Array<std.bytes.Bytes>, prefixMatch:Bool = false,
			independentSegments:Bool = false):Bool {
		if (revision != 1 || computations != 0 || lastCommit != 0)
			throw new compiler.core.InternalError("a query store is loaded into a new database");
		function unmapAll():Void {
			#if !wasm
			for (bytes in segments)
				runtime.StoreNatives.unmap(bytes);
			#end
		}
		var readers:Array<compiler.query.QueryStore.QueryStoreReader> = [], last = 0, maxRev = 0, maxInputRev = 1;
		for (bytes in segments) {
			var input = compiler.query.QueryStore.QueryStoreReader.open(bytes);
			if (input == null) {
				unmapAll();
				return false;
			}
			var header = input.header;
			if (header.length != 2 || header[1] < 1 || header[1] > header[0]) {
				unmapAll();
				throw new compiler.core.InternalError("invalid query store header");
			}
			var storedIdentity = input.text();
			var matches = QueryStoreIdentity.matchesIdentity(identity, storedIdentity, prefixMatch);
			if ((!independentSegments && header[0] <= last) || !matches) {
				unmapAll();
				return false;
			}
			last = header[0];
			if (header[0] > maxRev)
				maxRev = header[0];
			if (header[1] > maxInputRev)
				maxInputRev = header[1];
			readers.push(input);
		}
		if (readers.length == 0) {
			unmapAll();
			return false;
		}
		mappedSegments = segments.copy();
		loadedIndependent = independentSegments;
		disagreedAt = independentSegments && readers.length > 1 ? maxRev + 1 : 0;
		var byName = new Map<String, QueryKindBase>(),
			eagerLoaded = new Map<String, QueryKindBase>(),
			seenKinds = new Map<Int, Bool>(),
			multi = readers.length > 1;
		for (kind in kinds)
			if (kind.persists())
				byName.set(kind.kindName, kind);
		loadedSegments = [];
		segmentKinds = [];
		pendingLazyCount = 0;
		tablesLoadedCount = 0;
		var eagerPerSegment:Array<Array<QueryKindBase>> = [];
		for (segIdx in 0...readers.length) {
			var input = readers[segIdx],
				bySaved:Array<Null<QueryKindBase>> = [],
				sectionStarts = [for (_ in 0...kinds.length) -1],
				sectionLengths = [for (_ in 0...kinds.length) 0],
				keysLoaded = [for (_ in 0...kinds.length) false],
				eagerSegment:Array<QueryKindBase> = [];
			for (_ in 0...input.int()) {
				var name = input.text(),
					saved = input.int(),
					length = input.sectionLength(),
					start = input.tell(),
					kind = byName.get(name);
				if (saved < 0 || saved > 0xFF || length < 0)
					throw new compiler.core.InternalError("invalid query store section");
				while (bySaved.length <= saved)
					bySaved.push(null);
				if (kind != null && bySaved.indexOf(kind) < 0) {
					bySaved[saved] = kind;
					sectionStarts[kind.index] = start;
					sectionLengths[kind.index] = length;
					if (!seenKinds.exists(kind.index)) {
						seenKinds.set(kind.index, true);
						segmentKinds.push(kind);
					}
					if (!kind.supportsLazyLoad()) {
						kind.loadKeys(input);
						keysLoaded[kind.index] = true;
						if (multi)
							saveSegmentKeys(kind, segIdx);
						eagerSegment.push(kind);
						eagerLoaded.set(name, kind);
					} else if (kind.pendingDatabase == null) {
						kind.pendingDatabase = this;
						pendingLazyCount++;
						kind.onDeferLoad();
					}
				}
				input.seek(start + length);
			}
			// A store of this identity was written with these leading tables; a reader without optional backend registries may
			// omit trailing backend-owned tables. Fewer tables or mismatched leading table names indicate a broken store.
			if (input.int() < tables.length)
				throw new compiler.core.InternalError("a query store segment holds other object tables");
			var load = new compiler.query.QueryStore.QueryStoreLoad(bySaved, this, segIdx, keysLoaded, multi);
			loadedSegments.push(new LoadedSegment(segIdx, input, bySaved, load, sectionStarts, sectionLengths,
				keysLoaded, input.tell()));
			eagerPerSegment.push(eagerSegment);
		}
		for (segIdx in 0...loadedSegments.length) {
			var seg = loadedSegments[segIdx], eagerSegment = eagerPerSegment[segIdx];
			for (kind in eagerSegment) {
				var reqTables = requiredTableCount(kind);
				if (reqTables > 0) {
					ensureTablesLoaded(reqTables);
					if (multi)
						bindSegmentTables(seg, reqTables);
				}
				if (multi)
					restoreSegmentKeys(kind, segIdx);
				kind.loadMemos(seg.input, seg.load);
			}
		}
		for (kind in eagerLoaded)
			kind.finishLoad();
		if (pendingLazyCount == 0)
			finishAllLazyLoads();
		// A revision of its own, after every one the store's memos were verified at: nothing loaded is current without verifying it.
		var header = readers[readers.length - 1].header;
		savedAt = independentSegments ? maxRev : header[0];
		revision = savedAt + 1;
		inputRevision = independentSegments ? maxInputRev : header[1];
		buildRevision = revision;
		commitRevisions[0] = revision;
		return true;
	}

	function requiredTableCount(kind:QueryKindBase):Int {
		if (tables.length == 0)
			return 0;
		var needed = kind.requiredTable();
		if (needed != null) {
			var idx = tables.indexOf(needed);
			return idx >= 0 ? idx + 1 : tables.length;
		}
		return kind.needsAllTables() ? tables.length : 0;
	}

	function ensureTablesLoaded(count:Int):Void {
		if (count <= tablesLoadedCount)
			return;
		var multi = loadedSegments.length > 1;
		for (tableIdx in tablesLoadedCount...count) {
			var table = tables[tableIdx];
			table.independentLoad = loadedIndependent;
			for (seg in loadedSegments) {
				var input = seg.input, savedPos = input.tell();
				if (tableIdx == 0)
					input.verifyRangeParallel(seg.nextTableAt, input.bodyEnd() - seg.nextTableAt);
				input.seek(seg.nextTableAt);
				if (input.text() != table.name)
					throw new compiler.core.InternalError("a query store segment holds other object tables");
				table.load(input);
				if (multi) {
					while (seg.tableStates.length <= tableIdx)
						seg.tableStates.push(null);
					seg.tableStates[tableIdx] = table.captureSegmentState();
				}
				seg.nextTableAt = input.tell();
				seg.tablesLoaded = tableIdx + 1;
				input.seek(savedPos);
			}
		}
		tablesLoadedCount = count;
	}

	function bindSegmentTables(seg:LoadedSegment, count:Int):Void {
		for (tableIdx in 0...count) {
			var state = tableIdx < seg.tableStates.length ? seg.tableStates[tableIdx] : null;
			if (state != null)
				state.restore();
		}
	}

	function saveSegmentKeys(kind:QueryKindBase, segIdx:Int):Void {
		var saved = kind.savedSegmentKeys;
		if (saved == null) {
			saved = [for (_ in 0...loadedSegments.length) null];
			kind.savedSegmentKeys = saved;
		}
		while (saved.length <= segIdx)
			saved.push(null);
		saved[segIdx] = kind.captureKeyState();
		kind.activeKeySegment = segIdx;
	}

	function restoreSegmentKeys(kind:QueryKindBase, segIdx:Int):Void {
		if (kind.activeKeySegment == segIdx)
			return;
		var saved = kind.savedSegmentKeys;
		if (saved != null && segIdx < saved.length) {
			var state = saved[segIdx];
			if (state != null) {
				kind.restoreKeyState(state);
				kind.activeKeySegment = segIdx;
			}
		}
	}

	/** Ensures `kind`'s keys are loaded for segment `segIdx` so `QueryStoreLoad.read` can translate saved keys. */
	@:allow(compiler.query)
	function ensureKeysLoaded(kind:QueryKindBase, segIdx:Int):Void {
		var seg = loadedSegments[segIdx], multi = loadedSegments.length > 1;
		if (seg.keysLoaded[kind.index]) {
			if (multi)
				restoreSegmentKeys(kind, segIdx);
			return;
		}
		if (seg.sectionStarts[kind.index] < 0)
			return;
		var savedPos = seg.input.tell();
		loadSegmentKeys(kind, seg);
		seg.input.seek(savedPos);
	}

	/** Loads the keys `seg` holds of `kind`, over those of the segment before it where they are written as what changed. */
	function loadSegmentKeys(kind:QueryKindBase, seg:LoadedSegment):Void {
		if (!loadedIndependent && kind.keysFollowEarlierSegments()) {
			var before = seg.index - 1;
			while (before >= 0 && loadedSegments[before].sectionStarts[kind.index] < 0)
				before--;
			if (before >= 0)
				ensureKeysLoaded(kind, before);
		}
		seg.input.seek(seg.sectionStarts[kind.index]);
		kind.loadKeys(seg.input);
		seg.keysLoaded[kind.index] = true;
		if (loadedSegments.length > 1)
			saveSegmentKeys(kind, seg.index);
	}

	/** Loads `kind`'s deferred keys and memos across all segments of the loaded store, then runs `finishLoad`. */
	@:allow(compiler.query)
	function ensureKindLoaded(kind:QueryKindBase):Void {
		if (kind.pendingDatabase != this)
			return;
		kind.pendingDatabase = null;
		pendingLazyCount--;
		var reqTables = requiredTableCount(kind);
		if (reqTables > 0)
			ensureTablesLoaded(reqTables);
		var multi = loadedSegments.length > 1;
		var latest = -1;
		if (multi && !loadedIndependent && kind.replacesEarlierSegments())
			for (seg in loadedSegments)
				if (seg.sectionStarts[kind.index] >= 0)
					latest = seg.index;
		for (seg in loadedSegments) {
			var start = seg.sectionStarts[kind.index];
			if (start < 0)
				continue;
			var input = seg.input, savedPos = input.tell();
			var secLen = seg.sectionLengths[kind.index];
			if (secLen > 0)
				input.verifyRangeParallel(start, secLen);
			// Keep checksum verification, but avoid decoding a snapshot that will be discarded.
			if (seg.index < latest)
				continue;
			if (!seg.keysLoaded[kind.index])
				loadSegmentKeys(kind, seg);
			else if (multi)
				restoreSegmentKeys(kind, seg.index);
			if (reqTables > 0 && multi)
				bindSegmentTables(seg, reqTables);
			kind.loadMemos(input, seg.load);
			input.seek(savedPos);
		}
		kind.finishLoad();
		if (pendingLazyCount == 0)
			finishAllLazyLoads();
	}

	/** Cancels a pending deferred load when `kind` is cleared before being accessed. */
	@:allow(compiler.query)
	function cancelLazyKind(kind:QueryKindBase):Void {
		if (kind.pendingDatabase != this)
			return;
		kind.pendingDatabase = null;
		pendingLazyCount--;
		if (pendingLazyCount == 0 && loadedSegments.length > 0)
			finishAllLazyLoads();
	}

	/** Materializes all remaining deferred kinds and object tables before saving a store segment. */
	public function flushLazyLoads():Void {
		if (pendingLazyCount == 0 && loadedSegments.length == 0)
			return;
		for (kind in segmentKinds)
			if (kind.pendingDatabase == this)
				ensureKindLoaded(kind);
		if (loadedSegments.length > 0) {
			ensureTablesLoaded(tables.length);
			finishAllLazyLoads();
		}
	}

	function finishAllLazyLoads():Void {
		for (kind in segmentKinds) {
			kind.endSegment();
			kind.savedSegmentKeys = null;
			kind.activeKeySegment = -1;
		}
		for (tableIdx in 0...tablesLoadedCount)
			tables[tableIdx].finishLoad();
		loadedSegments = [];
		segmentKinds = [];
		tablesLoadedCount = 0;
	}

	/** Deterministically releases any memory-mapped query store segments held by this database. */
	public function close():Void {
		var segments = mappedSegments;
		releaseLoaded();
		#if !wasm
		for (bytes in segments)
			runtime.StoreNatives.unmap(bytes);
		#end
	}

	/**
	 * Lets go of the loaded segments, whose values no kind reads any more, but for what already read from them holds its own part
	 * (a stored body not decoded yet).
	 */
	public function releaseLoaded():Void {
		for (kind in segmentKinds) {
			if (kind.pendingDatabase == this)
				kind.pendingDatabase = null;
			kind.endSegment();
			kind.savedSegmentKeys = null;
			kind.activeKeySegment = -1;
		}
		loadedSegments = [];
		segmentKinds = [];
		pendingLazyCount = 0;
		tablesLoadedCount = 0;
		mappedSegments = [];
	}

	/**
	 * The section persisted kind `name` wrote in `segment`, a segment of a store of `identity`, with the reader at its start; null
	 * when the segment is not a store of this version or of `identity`, or holds no such section. For a kind read on its own,
	 * without a load (`compiler.compilation.BuildResults.answer`).
	 */
	public static function storedSection(identity:String, segment:std.bytes.Bytes,
			name:String):Null<compiler.query.QueryStore.QueryStoreReader> {
		var input = compiler.query.QueryStore.QueryStoreReader.open(segment);
		if (input == null || input.header.length != 2 || input.text() != identity)
			return null;
		for (_ in 0...input.int()) {
			// A kind's name, its number in the segment, then its section's length.
			var kind = input.text();
			input.int();
			var length = input.sectionLength(), start = input.tell();
			if (kind == name)
				return input;
			input.seek(start + length);
		}
		return null;
	}

	/**
	 * The first object table of `segment`, a segment of a store of `identity`, with the reader at its start; null when the segment is
	 * not a store of this version or of `identity`, or its first table is not `name`. For objects read again from a store this
	 * process wrote, without a load (`compiler.ir.codec.IrFunctionTable.evict`).
	 */
	public static function storedFirstTable(identity:String, segment:std.bytes.Bytes,
			name:String):Null<compiler.query.QueryStore.QueryStoreReader> {
		var input = compiler.query.QueryStore.QueryStoreReader.open(segment);
		if (input == null || input.header.length != 2 || input.text() != identity)
			return null;
		for (_ in 0...input.int()) {
			input.text();
			input.int();
			input.skipSection();
		}
		return input.int() > 0 && input.text() == name ? input : null;
	}

	/** Runs `fn` without recording its reads into any enclosing recording frame. */
	public function untracked<T>(fn:() -> T):T {
		enter(-1, -1, false);
		try {
			var result = fn();
			leave();
			return result;
		} catch (error:Exception) {
			leave();
			throw error;
		}
	}

	/** Starts a frame recording what a stage computing outside the database reads, until the matching `endRecording`. */
	public function beginRecording():Void
		enter(-1, -1, true);

	/** Ends the frame `beginRecording` started last: what it read, in order, each read once. */
	public function endRecording():Array<Int> {
		var top = frames.length - FRAME;
		if (top < 0 || frames[top] != -1 || frames[top + 2] < 0)
			throw new compiler.core.InternalError("no stage frame is recording");
		var recorded = leaveWithReads();
		if (recorded == null)
			throw new compiler.core.InternalError("no stage frame is recording");
		return recorded;
	}

	/** Whether a frame records reads: a read now is recorded. */
	public var recording(get, never):Bool;

	inline function get_recording():Bool
		return frames.length > 0 && frames[frames.length - FRAME + 2] >= 0;

	/** The stamp of the frame on top, unique to it, or 0 with no frame: what a reader keeping answers per frame compares. */
	public var frameStamp(get, never):Int;

	inline function get_frameStamp():Int
		return frames.length == 0 ? 0 : frames[frames.length - FRAME + 3];

	/** How many frames are on the stack. */
	public var depth(get, never):Int;

	inline function get_depth():Int
		return Math.trunc(frames.length / FRAME);

	/** A stamp no frame has, for a caller that marks keys itself (`QueryKindBase.firstRecord`), as merging two read lists does. */
	public function newStamp():Int
		return ++lastStamp;

	/** Records that the frame on top read `key` of `kind`, once per frame. */
	public function record(kind:QueryKindBase, key:Int):Void {
		var frames = this.frames, top = frames.length - FRAME;
		if (top >= 0 && frames[top + 2] >= 0 && kind.firstRecord(key, frames[top + 3])) {
			if (key > QueryRead.KEY_MASK)
				throw new compiler.core.InternalError("query key " + key + " of " + kind.kindName
					+ " does not fit a read");
			reads.push(QueryRead.of(kind.index, key));
			marks++;
		}
	}

	@:allow(compiler.query)
	function countComputation():Void
		computations++;

	@:allow(compiler.query)
	inline function kindAt(index:Int):QueryKindBase
		return kinds[index];

	/** Starts a revision within the build, not an input's: what changes from here on changes after what was verified before. */
	public function advance():Int
		return ++revision;

	@:allow(compiler.query)
	function inputChanged():Int {
		inputRevision = ++revision;
		return revision;
	}

	@:allow(compiler.query)
	function enter(kind:Int, key:Int, recording:Bool):Void {
		var frames = this.frames;
		frames.push(kind);
		frames.push(key);
		frames.push(recording ? reads.length : -1);
		frames.push(++lastStamp);
		frames.push(marks);
	}

	/** Where the reads of the frame on top start in `reads`: they run to its end. */
	@:allow(compiler.query)
	inline function topReads():Int
		return frames[frames.length - FRAME + 2];

	/**
	 * Pops the top frame, and its reads with it. When it or a frame inside it recorded anything, the nearest recording frame below
	 * takes its marks again, which those overwrote.
	 */
	@:allow(compiler.query)
	function leave():Void {
		var frames = this.frames,
			top = frames.length - FRAME,
			from = frames[top + 2],
			recordedInside = frames[top + 4] != marks;
		frames.resize(top);
		if (from < 0)
			return;
		reads.resize(from);
		if (!recordedInside)
			return;
		var below = top - FRAME;
		while (below >= 0 && frames[below + 2] < 0)
			below -= FRAME;
		if (below >= 0) {
			var stamp = frames[below + 3];
			for (index in frames[below + 2]...from) {
				var read = reads[index];
				kinds[QueryRead.kind(read)].firstRecord(QueryRead.key(read), stamp);
			}
		}
	}

	/** Pops the top frame (`leave`), giving a copy of its reads; null for a verification. */
	@:allow(compiler.query)
	function leaveWithReads():Null<Array<Int>> {
		var from = topReads();
		var taken = from < 0 ? null : [for (index in from...reads.length) reads[index]];
		leave();
		return taken;
	}

	/** Whether the frame on top is the computation of (`kind`, `key`). */
	@:allow(compiler.query)
	inline function computing(kind:Int, key:Int):Bool {
		var top = frames.length - FRAME;
		return top >= 0 && frames[top] == kind && frames[top + 1] == key && frames[top + 2] >= 0;
	}

	/** Whether (`kind`, `key`) is being computed or verified: a frame on the stack is its. */
	@:allow(compiler.query)
	inline function onStack(kind:Int, key:Int):Bool {
		var frames = this.frames, top = frames.length - FRAME;
		while (top >= 0 && (frames[top] != kind || frames[top + 1] != key))
			top -= FRAME;
		return top >= 0;
	}

	/** The queries from the first time (`kind`, `key`) is on the stack to the top, then (`kind`, `key`) again. */
	@:allow(compiler.query)
	function activePath(kind:Int, key:Int):Array<String> {
		var start = 0;
		while (start < frames.length && !(frames[start] == kind && frames[start + 1] == key))
			start += FRAME;
		var path = [];
		var index = start;
		while (index < frames.length) {
			if (frames[index] >= 0)
				path.push(kinds[frames[index]].describe(frames[index + 1]));
			index += FRAME;
		}
		path.push(kinds[kind].describe(key));
		return path;
	}
}

/** Per-segment metadata kept by `QueryDatabase` while any persisted kind's load is deferred. */
private class LoadedSegment {
	public final index:Int;
	public final input:compiler.query.QueryStore.QueryStoreReader;
	public final bySaved:Array<Null<QueryKindBase>>;
	public final load:compiler.query.QueryStore.QueryStoreLoad;
	public final sectionStarts:Array<Int>;
	public final sectionLengths:Array<Int>;
	public final keysLoaded:Array<Bool>;
	public var nextTableAt:Int;
	public var tablesLoaded:Int = 0;
	public final tableStates:Array<Null<compiler.query.QueryStore.QueryTableState>> = [];

	public function new(index:Int, input:compiler.query.QueryStore.QueryStoreReader,
			bySaved:Array<Null<QueryKindBase>>, load:compiler.query.QueryStore.QueryStoreLoad,
			sectionStarts:Array<Int>, sectionLengths:Array<Int>, keysLoaded:Array<Bool>, nextTableAt:Int) {
		this.index = index;
		this.input = input;
		this.bySaved = bySaved;
		this.load = load;
		this.sectionStarts = sectionStarts;
		this.sectionLengths = sectionLengths;
		this.keysLoaded = keysLoaded;
		this.nextTableAt = nextTableAt;
	}
}

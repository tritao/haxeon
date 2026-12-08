package compiler.query;

import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;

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

	public function register<K:QueryKindBase>(kind:K):K {
		if (kindNames.exists(kind.kindName))
			throw new compiler.core.InternalError("two query kinds are named " + kind.kindName);
		kindNames.set(kind.kindName, true);
		kind.register(kinds.length);
		kinds.push(kind);
		return kind;
	}

	/** By family (`QueryKindBase.family`), what registers a kind of it by name. */
	final makers:Map<String, String -> Void> = [];

	/**
	 * Says how to register a kind of `family` named so, which an owner does only when first used: a load that finds such a kind in a
	 * store but not registered calls `make` with its name before it reads the kind, so the kind's memos are loaded with the others.
	 */
	public function makesKinds(family:String, @:escaping make:String->Void):Void
		makers.set(family, make);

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
	 * are undone. Anything found for the revision was found over the results undone, so a rollback that undid something starts a
	 * revision. A result undone takes back the revision it changed at, older than what was computed over the undone one, so what
	 * was computed after the commit is dropped too: verified against the older revision, it would hold.
	 */
	public function rollBack(commit:Int):Void {
		if (commit < rollbackFloor)
			throw new compiler.core.InternalError("query results cannot return to commit " + commit + ", before "
				+ rollbackFloor);
		var undone = false, since = commitRevisions[commit];
		for (kind in kinds) {
			if (kind.undoAfter(commit))
				undone = true;
			kind.forgetStateAfter(since);
		}
		if (!undone)
			return;
		revision++;
		for (kind in kinds)
			kind.forgetComputedAfter(since);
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

	/** The revision of the last segment written or loaded (`save`, `load`): a segment holds what changed after it. */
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
		if (frames.length > 0)
			throw new compiler.core.InternalError("a query store is written between builds");
		if (!readsComplete)
			throw new compiler.core
				.InternalError("a query store is not written from a database whose reads are partial");
		var output = new compiler.query.QueryStore.QueryStoreWriter(),
			persisted = [for (kind in kinds) if (kind.persists()) kind],
			since = whole ? 0 : savedAt;
		if (whole)
			for (table in tables)
				table.restart();
		output.text(identity);
		output.int(persisted.length);
		for (kind in persisted) {
			output.text(kind.kindName);
			output.text(kind.family);
			output.int(kind.index);
			var start = output.beginSection();
			kind.save(output, since);
			output.endSection(start);
		}
		// After the kinds: their values number the objects they hold. A load reads the tables before the memos.
		output.int(tables.length);
		for (table in tables) {
			output.text(table.name);
			table.save(output);
		}
		savedAt = revision;
		return output.finish([revision, inputRevision]);
	}

	/**
	 * Loads a store's segments, oldest first, into this database, which has registered its kinds and computed nothing yet: each
	 * persisted kind takes the memos the segments hold for it, a later segment's in place of an earlier one's, and the revisions
	 * go on from the last segment's. A memo that read a kind this process does not persist, or a key it does not have, never
	 * holds, as nothing would say whether what it read changed; a computed kind keeps its value for early cutoff
	 * (`ComputedQueryKind`). Returns false, loading nothing, when a segment is not a store of this
	 * version or of `identity`, or the segments are not in order.
	 */
	public function load(identity:String, segments:Array<haxe.io.Bytes>):Bool {
		if (revision != 1 || computations != 0 || lastCommit != 0)
			throw new compiler.core.InternalError("a query store is loaded into a new database");
		var readers = [], last = 0;
		for (bytes in segments) {
			var input = compiler.query.QueryStore.QueryStoreReader.open(bytes);
			if (input == null)
				return false;
			var header = input.header;
			if (header.length != 2 || header[1] < 1 || header[1] > header[0])
				throw new compiler.core.InternalError("invalid query store header");
			if (header[0] <= last || input.text() != identity)
				return false;
			last = header[0];
			readers.push(input);
		}
		if (readers.length == 0)
			return false;
		var byName = new Map<String, QueryKindBase>(), loaded = new Map<String, QueryKindBase>();
		for (kind in kinds)
			if (kind.persists())
				byName.set(kind.kindName, kind);
		for (input in readers) {
			var bySaved:Array<Null<QueryKindBase>> = [], segment:Array<QueryKindBase> = [];
			for (_ in 0...input.int()) {
				var name = input.text(),
					family = input.text(),
					saved = input.int(),
					length = input.int(),
					start = input.tell(),
					kind = byName.get(name);
				if (kind == null && family != "")
					kind = made(family, name, byName);
				if (saved < 0 || saved > 0xFF || length < 0)
					throw new compiler.core.InternalError("invalid query store section");
				while (bySaved.length <= saved)
					bySaved.push(null);
				if (kind != null && bySaved.indexOf(kind) < 0) {
					bySaved[saved] = kind;
					kind.loadKeys(input);
					segment.push(kind);
					loaded.set(name, kind);
				}
				input.seek(start + length);
			}
			// A store of this identity was written by a process with these tables: other tables are a broken store.
			if (input.int() != tables.length)
				throw new compiler.core.InternalError("a query store segment holds other object tables");
			for (table in tables) {
				if (input.text() != table.name)
					throw new compiler.core.InternalError("a query store segment holds other object tables");
				table.load(input);
			}
			var load = new compiler.query.QueryStore.QueryStoreLoad(bySaved);
			for (kind in segment)
				kind.loadMemos(input, load);
			for (kind in segment)
				kind.endSegment();
		}
		for (kind in loaded)
			kind.finishLoad();
		for (table in tables)
			table.finishLoad();
		// A revision of its own, after every one the store's memos were verified at: nothing loaded is current without verifying it.
		var header = readers[readers.length - 1].header;
		savedAt = header[0];
		revision = header[0] + 1;
		inputRevision = header[1];
		buildRevision = revision;
		commitRevisions[0] = revision;
		return true;
	}

	/**
	 * The section persisted kind `name` wrote in `segment`, a segment of a store of `identity`, with the reader at its start; null
	 * when the segment is not a store of this version or of `identity`, or holds no such section. For a kind read on its own,
	 * without a load (`compiler.compilation.BuildResults.answer`).
	 */
	public static function storedSection(identity:String, segment:haxe.io.Bytes,
			name:String):Null<compiler.query.QueryStore.QueryStoreReader> {
		var input = compiler.query.QueryStore.QueryStoreReader.open(segment);
		if (input == null || input.header.length != 2 || input.text() != identity)
			return null;
		for (_ in 0...input.int()) {
			// A kind's name, its family's, its number in the segment, then its section's length.
			var kind = input.text();
			input.text();
			input.int();
			var length = input.int(), start = input.tell();
			if (kind == name)
				return input;
			input.seek(start + length);
		}
		return null;
	}

	/** The kind `name` of `family`, which its family's maker registers (`makesKinds`); null when it makes no persisted kind so named. */
	function made(family:String, name:String, byName:Map<String, QueryKindBase>):Null<QueryKindBase> {
		var make = makers.get(family);
		if (make == null)
			return null;
		var first = kinds.length;
		make(name);
		for (index in first...kinds.length) {
			var kind = kinds[index];
			if (kind.persists())
				byName.set(kind.kindName, kind);
		}
		return byName.get(name);
	}

	/** Starts a frame recording what a stage computing outside the database reads, until the matching `endRecording`. */
	public function beginRecording():Void
		enter(-1, -1, true);

	/** Ends the frame `beginRecording` started last: what it read, in order, each read once. */
	public function endRecording():Array<Int> {
		var top = frames.length - FRAME;
		if (top < 0 || frames[top] != -1 || frames[top + 2] < 0)
			throw new compiler.core.InternalError("no stage frame is recording");
		return leaveWithReads();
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
		return Std.int(frames.length / FRAME);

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

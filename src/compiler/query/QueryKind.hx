package compiler.query;

import compiler.query.QueryErrors.QueryCycle;
import compiler.query.QueryErrors.QueryReuseMismatch;
import compiler.query.QueryMemoryClass.QueryKindMemory;

/**
 * A recorded read: a kind's index and a key in one Int (of a computed kind, the key's slot, `ComputedQueryKind.slotOf`), so that a
 * memo's reads are one array of Ints. A kind registered first has index 0, so its reads are its keys.
 */
class QueryRead {
	public static inline final KEY_BITS = 24;
	public static inline final KEY_MASK = 0xFFFFFF;

	public static inline function of(kind:Int, key:Int):Int
		return (kind << KEY_BITS) | key;

	public static inline function kind(read:Int):Int
		return read >>> KEY_BITS;

	public static inline function key(read:Int):Int
		return read & KEY_MASK;

	/**
	 * Lengthens `column` to `length` with zeros. Not `resize` alone: the Haxe interpreter, which runs the compiler in some tests,
	 * fills what `resize` adds with null.
	 */
	public static function extend(column:Array<Int>, length:Int):Void {
		var from = column.length;
		column.resize(length);
		for (index in from...length)
			column[index] = 0;
	}
}

/**
 * What the database needs of a kind without knowing its value type. A class, not an interface: HashLink calls an interface method
 * by name, a class method through its table.
 */
class QueryKindBase {
	public var kindName(default, null):String;

	/** The kind's position in its database; -1 until registered. */
	public var index(default, null):Int = -1;

	/** Declared memory retention class for this kind (`docs/design/COMPILER_FOUNDATIONS.md`, gap 3). */
	public var memoryClass(default, null):QueryMemoryClass = Decides;

	/** Whether this kind's memory class was explicitly declared. */
	public var memoryClassDeclared(default, null):Bool = false;

	@:allow(compiler.query)
	function setMemoryClass(value:QueryMemoryClass):Void {
		memoryClass = value;
		memoryClassDeclared = true;
	}

	/** Releases build-local scratch buffers (such as deduplication stamps) between requests. */
	@:allow(compiler.query)
	function releaseScratch():Void {
		clearRecorded();
		verifiedAt.narrow();
		changes.narrow();
	}

	/** Drops every value the kind keeps, for the census that releases the kinds one at a time; nothing where a kind keeps none. */
	public function dropValues():Void {}

	/** Reports estimated retained, history, and scratch bytes for this kind. */
	public function memoryUsage():QueryKindMemory
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: 0,
			liveEntries: 0,
			estimatedBytes: verifiedAt.bytes() + changes.bytes(),
			historyBytes: 0,
			scratchBytes: recordedScratchBytes()
		};

	/** The recording frame that last recorded each key (`QueryDatabase.record`), promoted to dense once a build records many keys. */
	var recordedBy:Array<Int> = [];

	var recordedSparse:Null<Map<Int, Int>> = null;
	var recordedSparseCount = 0;

	inline function recordedScratchBytes():Int
		return recordedBy.length * 4 + (recordedSparse == null ? 0 : recordedSparseCount * 16 + 64);

	/**
	 * For a kind that keeps its memos in columns (`ComputedQueryKind`, `IrStageFacts`), by the key a read of it records (`readOf`):
	 * the revision its memo was last verified at (0 for none) and the revision it last changed at. A verification reads a key
	 * verified in its revision here without a call (most reads are of such keys); other kinds leave them empty.
	 */
	var verifiedAt = new NarrowColumn();

	var changes = new NarrowColumn();

	/**
	 * Whether `changes` holds every key's change as it stands, with nothing to verify (a summary between its runs, `QuerySummary`):
	 * a verification reads it without a call too, and a key past it never changed.
	 */
	var settled = false;

	function new(name:String)
		kindName = name;

	@:allow(compiler.query.QueryDatabase)
	function register(index:Int):Void {
		if (this.index >= 0)
			throw new compiler.core.InternalError("query kind " + kindName + " is registered twice");
		if (index > (0xFF:Int))
			throw new compiler.core.InternalError("a query database holds at most 256 kinds");
		this.index = index;
	}

	/**
	 * The revision at which `key`'s value last changed when it is known without a call: it was verified at `revision`, or the kind
	 * is settled; else -1.
	 */
	public inline function changeIfVerified(key:Int, revision:Int):Int
		return settled ? (key < changes.length ? changes[key] : 0) : ((key < verifiedAt.length
			&& verifiedAt[key] == revision) ? changes[key] : -1);

	/** The key a read of `key` records, which `changeIfVerified` and `changedAt` take; -1 when `key` has no memo. */
	public function readOf(key:Int):Int
		return key;

	/** The revision at which `key`'s value last changed, bringing it up to date first. */
	public function changedAt(database:QueryDatabase, key:Int):Int
		throw new compiler.core.InternalError("query kind " + kindName + " has no changedAt");

	/** Drops the computed memos not used since revision `since`, when the kind was used since; returns how many. Inputs are kept. */
	public function sweep(since:Int):Int
		return 0;

	/** Gives `visit` every read (`QueryRead`) the kind's memos or results hold, for `QueryDatabase.forgetUnread`. */
	@:allow(compiler.query.QueryDatabase)
	function eachRead(visit:(Int) -> Void):Void {}

	/**
	 * Lets go of the keys no memo of the database reads, before the last store its process writes (`QueryDatabase.forgetUnread`): the
	 * store would name them to the process that replaces this one, and that one to the next.
	 */
	@:allow(compiler.query.QueryDatabase)
	function forgetUnread(database:QueryDatabase):Void {}

	/** Drops the memos computed after revision `since`: a rollback undid results they may have read (`QueryDatabase.rollBack`). Returns whether any memo was dropped. */
	@:allow(compiler.query.QueryDatabase)
	function forgetComputedAfter(since:Int):Bool
		return false;

	/**
	 * Drops the values a build put from its own state after revision `since` (`ComputedQueryKind`'s `ofState`): the state a rollback
	 * returns to did not make them, whether or not it undid any result. Returns whether any memo was dropped.
	 */
	@:allow(compiler.query.QueryDatabase)
	function forgetStateAfter(since:Int):Bool
		return false;

	/** Whether this kind stores cached slot/memo references that must be cleared when a rollback drops computed memos. */
	@:allow(compiler.query.QueryDatabase)
	function holdsMemoNames():Bool
		return false;

	/**
	 * Marks the results the build in progress wrote as taken by commit `commit` (`QueryDatabase.commit`). A computed memo is a
	 * function of its reads whichever build made it, so only results a stage wrote (`RecordedQueryKind`) take part.
	 */
	@:allow(compiler.query.QueryDatabase)
	function commitWrites(commit:Int):Void {}

	/**
	 * Whether `undoAfter(commit)` would undo a result a memo may have read (a value no memo reads, `WrittenQueryKind`'s, is undone
	 * without it): the rollback then starts a revision before undoing (`QueryDatabase.rollBack`).
	 */
	@:allow(compiler.query.QueryDatabase)
	function undoesResultsAfter(commit:Int):Bool
		return false;

	/** Undoes the writes of the commits after `commit` and those no commit took. */
	@:allow(compiler.query.QueryDatabase)
	function undoAfter(commit:Int):Void {}

	/** Forgets what undoes the commits up to `through`: no rollback returns before it. */
	@:allow(compiler.query.QueryDatabase)
	function forgetUndo(through:Int):Void {}

	/**
	 * Where a computed kind's loaded memo whose reads are not all in this process (a kind or a key it does not persist) has its
	 * reads (`ComputedQueryKind`): it never holds, so it is computed again when used, but its value is still the one an equal
	 * result keeps (early cutoff), with the revision it changed at, so its readers hold.
	 */
	static inline final UNKNOWN_READS = -1;

	/**
	 * How the kind's keys are named in a store (ADR 0025 decision 3); null for a kind that is not persisted, which a new process
	 * starts empty, and whose readers a load drops (`QueryStoreLoad.read`).
	 */
	var keyIdentity:Null<compiler.query.QueryStore.QueryKeyIdentity> = null;

	/** Whether the kind is written to a store (`QueryDatabase.save`). */
	public inline function persists():Bool
		return keyIdentity != null;

	/** Where in a store being loaded this kind's memos start, after its keys (`loadKeys`). */
	var loadedMemosAt = -1;

	/** Whether this kind still has a deferred load pending from a query store segment. */
	public inline function hasPendingLoad():Bool
		return pendingDatabase != null;

	/** The database holding a deferred query store load for this kind; null once loaded or when none is pending. */
	@:allow(compiler.query)
	var pendingDatabase:Null<QueryDatabase> = null;

	/** For a multi-segment deferred load: which segment's key state is currently active in this kind, and saved states per segment. */
	@:allow(compiler.query)
	var activeKeySegment = -1;

	@:allow(compiler.query)
	var savedSegmentKeys:Null<Array<Null<QueryKeyState>>> = null;

	/** Whether this kind supports deferred loading from a query store (`QueryDatabase.load`). */
	@:allow(compiler.query)
	function supportsLazyLoad():Bool
		return false;

	/**
	 * True only for lazy kinds whose section replaces all earlier state, including when empty.
	 * Loading the latest section must not depend on loading the kind's earlier keys or memos.
	 */
	@:allow(compiler.query)
	function replacesEarlierSegments():Bool
		return false;

	/**
	 * Whether a segment may hold the kind's keys as what changed since the segment before it: `loadKeys` is then called with that
	 * segment's key state in place (`captureKeyState`).
	 */
	@:allow(compiler.query)
	function keysFollowEarlierSegments():Bool
		return false;

	/** The last object table this kind needs loaded before `loadMemos` runs, or null for none (`needsAllTables` when true). */
	@:allow(compiler.query)
	function requiredTable():Null<compiler.query.QueryStore.QueryObjectTable>
		return null;

	/** Whether this kind needs all object tables loaded before `loadMemos` runs when `requiredTable()` is null. */
	@:allow(compiler.query)
	function needsAllTables():Bool
		return false;

	/** Called when `QueryDatabase.load` defers loading this kind. */
	@:allow(compiler.query)
	function onDeferLoad():Void
		settled = false;

	/** Loads this kind's deferred keys and memos from its query store if pending. */
	public inline function ensureLoaded():Void {
		var db = pendingDatabase;
		if (db != null)
			db.ensureKindLoaded(this);
	}

	/** Cancels any pending deferred load when this kind is explicitly cleared. */
	inline function cancelPendingLoad():Void {
		var db = pendingDatabase;
		if (db != null)
			db.cancelLazyKind(this);
	}

	/** Captures key state read by `loadKeys` for multi-segment deferred loads. */
	@:allow(compiler.query)
	function captureKeyState():QueryKeyState
		return new QueryKeyState([], loadedMemosAt, [], 0);

	/** Restores key state captured by `captureKeyState` for multi-segment deferred loads. */
	@:allow(compiler.query)
	function restoreKeyState(state:QueryKeyState):Void
		loadedMemosAt = state.memosAt;

	/**
	 * Writes the kind to a store's segment: every key it holds a memo for, which a load reads before any kind's memos (`loadKeys`),
	 * so that a read of any of them can be found again (`loadedRead`); then the memos computed or changed after revision `since`
	 * (0 for all), with what each read (`loadMemos`). A memo not written stays as the segment that last wrote it held it.
	 */
	@:allow(compiler.query.QueryDatabase)
	function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {}

	/** Whether a segment written now would hold a memo of this kind: one computed or changed after revision `since` (`save`). */
	@:allow(compiler.query.QueryDatabase)
	function changedSince(since:Int):Bool
		return false;

	@:allow(compiler.query.QueryDatabase)
	function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void {}

	@:allow(compiler.query.QueryDatabase)
	function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {}

	/** Forgets what a segment's load kept to find reads of this kind (`loadedRead`), once every kind took the segment's memos. */
	@:allow(compiler.query.QueryDatabase)
	function endSegment():Void {}

	/** Ends a load, once every segment is loaded. */
	@:allow(compiler.query.QueryDatabase)
	function finishLoad():Void {}

	/** What a read of key `saved`, as the store holds it, reads in this process (`readOf`); -1 when that key is not loaded. */
	@:allow(compiler.query)
	function loadedRead(saved:Int):Int
		return -1;

	/** The reads of a loaded memo, `count` of them, each as this process records it; null when one of them is not loaded. */
	function loadReads(input:compiler.query.QueryStore.QueryStoreReader, load:compiler.query.QueryStore.QueryStoreLoad,
			count:Int):Null<Array<Int>> {
		var reads = [], complete = true;
		for (_ in 0...count) {
			var read = load.read(input.int());
			if (read < 0)
				complete = false;
			reads.push(read);
		}
		return complete ? reads : null;
	}

	public function describe(key:Int):String
		return kindName + "(" + key + ")";

	/** Whether recording frame `stamp` has not recorded `key` yet, marking it recorded. */
	public inline function firstRecord(key:Int, stamp:Int):Bool {
		if (recordedBy.length > 0) {
			if (key < recordedBy.length) {
				if (recordedBy[key] == stamp)
					return false;
				recordedBy[key] = stamp;
				return true;
			}
			return firstRecordDenseGrow(key, stamp);
		}
		return firstRecordSparse(key, stamp);
	}

	function firstRecordDenseGrow(key:Int, stamp:Int):Bool {
		QueryRead.extend(recordedBy, key + 1 + (key >> 2));
		recordedBy[key] = stamp;
		return true;
	}

	function firstRecordSparse(key:Int, stamp:Int):Bool {
		var sparse = recordedSparse;
		if (sparse == null) {
			sparse = new Map<Int, Int>();
			recordedSparse = sparse;
		}
		var known = sparse.get(key);
		if (known != null) {
			if (known == stamp)
				return false;
			sparse.set(key, stamp);
			return true;
		}
		recordedSparseCount++;
		if (recordedSparseCount > 4096 && recordedSparseCount * 16 > key) {
			var maxKey = key;
			for (existing in sparse.keys())
				if (existing > maxKey)
					maxKey = existing;
			QueryRead.extend(recordedBy, maxKey + 1 + (maxKey >> 2));
			for (existing => seen in sparse)
				recordedBy[existing] = seen;
			recordedBy[key] = stamp;
			recordedSparse = null;
			recordedSparseCount = 0;
			return true;
		}
		sparse.set(key, stamp);
		return true;
	}

	/** Forgets which frames recorded which keys, for a kind that forgets its keys. */
	function clearRecorded():Void {
		if (recordedBy.length > 0)
			recordedBy = [];
		recordedSparse = null;
		recordedSparseCount = 0;
	}
}

/** One query's result, with what its computation read and when it last changed. */
/**
 * What reading one segment's keys left in a kind (`QueryKindBase.captureKeyState`), for a multi-segment deferred load: a later
 * segment's keys overwrite it, so it is restored before that segment's memos are read.
 */
final class QueryKeyState {
	/** By key as the segment saved it, what the kind reads it as here: its key, slot or fact id. */
	public final keys:Array<Int>;

	/** A summary's: by saved key, the revision its contribution changed at. */
	public final changes:Array<Int>;

	/** A summary's: the revision its whole value changed at. The declaration facts': 1 when `keys` lists them (`loadedListed`). */
	public final whole:Int;

	/** Where the segment's memos start. */
	public final memosAt:Int;

	public function new(keys:Array<Int>, memosAt:Int, changes:Array<Int>, whole:Int) {
		this.keys = keys;
		this.memosAt = memosAt;
		this.changes = changes;
		this.whole = whole;
	}
}

class Memo<V> {
	public var value:V;
	public var first:Int;
	public var second:Int;
	public var verifiedAt:Int;
	public var changedAt:Int;

	/** The revision `value` was computed at, which a verification does not move. */
	public var computedAt:Int;

	/** The reads of the computation that made `value` (`QueryRead`), in order. */
	public var reads:Array<Int>;

	public function new(value:V, first:Int, second:Int, revision:Int, reads:Array<Int>) {
		this.value = value;
		this.first = first;
		this.second = second;
		verifiedAt = revision;
		changedAt = revision;
		computedAt = revision;
		this.reads = reads;
	}
}

/**
 * A kind of query: an input, set from outside, or a derived query computed from its key by reading other queries through
 * the database. Keys are dense ids; a kind with richer keys interns them first. Values are owned (ADR 0003 decision 14) and
 * never mutated once returned.
 */
class QueryKind<V> extends QueryKindBase {
	final compute:Null<(QueryDatabase, Int) -> V>;
	final digestValue:(V, Digest) -> Void;
	final sameValue:(V, V) -> Bool;
	final onCycle:Null<(Int) -> V>;
	final keyName:Null<(Int) -> String>;
	final memos:Array<Null<Memo<V>>> = [];
	var active:Array<Bool> = [];
	final scratch = new Digest();

	function new(name:String, compute:Null<(QueryDatabase, Int) -> V>, @:escaping digestValue:(V, Digest) -> Void,
			@:escaping sameValue:(V, V) -> Bool, onCycle:Null<(Int) -> V>, keyName:Null<(Int) -> String>) {
		super(name);
		this.compute = compute;
		this.digestValue = digestValue;
		this.sameValue = sameValue;
		this.onCycle = onCycle;
		this.keyName = keyName;
	}

	/**
	 * Writes the kind to a store, its keys named by `identity`: each memo's digest, revisions and reads, not its value (ADR 0025
	 * decision 4, a fingerprint), as the digest is what an input's setting and a recomputation compare.
	 */
	public function persistAs(identity:compiler.query.QueryStore.QueryKeyIdentity):QueryKind<V> {
		keyIdentity = identity;
		return this;
	}

	/**
	 * By key, whether the memo lacks its value (`lacksValue`): it was loaded from a store, which holds its digest but not its
	 * value. Its readers verify against it as against any memo; a read of its value computes it again (an input's, sets it), and
	 * a value of the same digest keeps the revision it changed at. Null until a load, so a memo pays nothing for it.
	 */
	var valueless:Null<Array<Bool>> = null;

	inline function lacksValue(key:Int):Bool {
		var known = valueless;
		return known != null && key < known.length && known[key];
	}

	function markValueless(key:Int, lacking:Bool):Void {
		var known = valueless;
		if (known == null) {
			if (!lacking)
				return;
			valueless = known = [];
		}
		while (known.length <= key)
			known.push(false);
		known[key] = lacking;
	}

	/** By the key the segment being loaded held, the key it is in this process; -1 for one not loaded. */
	var loadedKeys:Array<Int> = [];

	/**
	 * Writes every memo's key, so that a read of any of them in this segment or a later one can be found again, and the memos
	 * computed or changed after revision `since`; the others are in an earlier segment, with what they read.
	 */
	override function changedSince(since:Int):Bool {
		for (memo in memos)
			if (memo != null && (memo.changedAt > since || memo.computedAt > since))
				return true;
		return false;
	}

	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {
		var identity = keyIdentity;
		if (identity == null)
			return;
		var kept = [for (key in 0...memos.length) if (memos[key] != null) key];
		output.int(kept.length);
		for (key in kept) {
			output.int(key);
			identity.write(key, output);
		}
		var written = [];
		for (key in kept) {
			var memo = memos[key];
			if (memo != null && (memo.changedAt > since || memo.computedAt > since))
				written.push(key);
		}
		output.int(written.length);
		for (key in written) {
			var memo = memos[key];
			if (memo == null)
				continue;
			output.int(key);
			output.int(memo.first);
			output.int(memo.second);
			output.int(memo.verifiedAt);
			output.int(memo.changedAt);
			output.int(memo.computedAt);
			output.int(memo.reads.length);
			output.ints(memo.reads, 0, memo.reads.length);
		}
	}

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void {
		var identity = keyIdentity;
		if (identity == null)
			throw new compiler.core.InternalError("query kind " + kindName + " is not persisted");
		loadedKeys = [];
		for (_ in 0...input.int()) {
			var saved = input.int(), key = identity.read(input);
			if (saved < 0 || saved > QueryRead.KEY_MASK)
				throw new compiler.core.InternalError("invalid key in query store");
			while (loadedKeys.length <= saved)
				loadedKeys.push(-1);
			loadedKeys[saved] = key;
		}
		loadedMemosAt = input.tell();
	}

	override function loadedRead(saved:Int):Int
		return saved < loadedKeys.length ? loadedKeys[saved] : -1;

	/** Takes the segment's memos, in place of what an earlier segment held for the same keys. */
	override function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {
		input.seek(loadedMemosAt);
		for (_ in 0...input.int()) {
			var key = loadedRead(input.int()),
				first = input.int(),
				second = input.int(),
				verified = input.int(),
				changed = input.int(),
				computed = input.int(),
				reads = loadReads(input, load, input.int());
			if (key < 0)
				continue;
			if (key >= memos.length)
				memos.resize(key + 1);
			if (reads == null) {
				// What it read is not in this process: an earlier segment's memo for the key is older still, so neither holds.
				memos[key] = null;
				markValueless(key, false);
				continue;
			}
			var memo = new Memo<V>(cast null, first, second, verified, reads);
			memo.changedAt = changed;
			memo.computedAt = computed;
			memos[key] = memo;
			markValueless(key, true);
		}
	}

	override function captureKeyState():QueryKeyState
		return new QueryKeyState(loadedKeys, loadedMemosAt, [], 0);

	override function restoreKeyState(state:QueryKeyState):Void {
		loadedKeys = state.keys;
		loadedMemosAt = state.memosAt;
	}

	override function endSegment():Void
		loadedKeys = [];

	/** A kind whose values are set from outside: source texts, options, the target profile. */
	public static function input<V>(name:String, @:escaping digest:(V, Digest) -> Void, @:escaping same:(V, V) -> Bool,
			?keyName:(Int) -> String):QueryKind<V>
		return new QueryKind<V>(name, null, digest, same, null, keyName);

	/**
	 * A kind computed by `compute`, which reads other queries only through the database. `onCycle` gives the value a read
	 * of this kind takes when it would close a cycle; without it, a cycle is an error.
	 */
	public static function derived<V>(name:String, @:escaping compute:(QueryDatabase, Int) -> V,
			@:escaping digest:(V, Digest) -> Void, @:escaping same:(V, V) -> Bool, ?onCycle:(Int) -> V,
			?keyName:(Int) -> String):QueryKind<V>
		return new QueryKind<V>(name, compute, digest, same, onCycle, keyName);

	override public function describe(key:Int):String
		return kindName + "(" + (keyName == null ? '$key' : keyName(key)) + ")";

	/** The value of input `key` as last set, or null when it is not set; records no read. */
	public function peek(key:Int):Null<V> {
		var memo = memoAt(key);
		return memo == null || lacksValue(key) ? null : memo.value;
	}

	@:allow(compiler.query.QueryDatabase)
	function get(database:QueryDatabase, key:Int):V {
		database.record(this, key);
		if (isActive(key)) {
			var recover = onCycle;
			if (recover == null)
				throw new QueryCycle(database.activePath(index, key));
			return recover(key);
		}
		return ensure(database, key).value;
	}

	@:allow(compiler.query.QueryDatabase)
	function set(database:QueryDatabase, key:Int, value:V):Void {
		if (compute != null)
			throw new compiler.core.InternalError("query " + describe(key) + " is derived, not an input");
		var memo = memoAt(key);
		// The same object is the same value: a stage that changes nothing hands back what it was given.
		if (memo != null && !lacksValue(key) && memo.value == value)
			return;
		scratch.reset();
		digestValue(value, scratch);
		if (memo != null && memo.first == scratch.first && memo.second == scratch.second) {
			memo.value = value;
			markValueless(key, false);
			return;
		}
		var revision = database.inputChanged();
		if (memo == null)
			placeMemo(key, new Memo(value, scratch.first, scratch.second, revision, []));
		else {
			memo.value = value;
			markValueless(key, false);
			memo.first = scratch.first;
			memo.second = scratch.second;
			memo.verifiedAt = revision;
			memo.changedAt = revision;
		}
	}

	/** Removes input `key`, as a module that leaves the program; a removed input starts a new revision. */
	@:allow(compiler.query.QueryDatabase)
	function remove(database:QueryDatabase, key:Int):Void {
		if (compute != null)
			throw new compiler.core.InternalError("query " + describe(key) + " is derived, not an input");
		if (memoAt(key) == null)
			return;
		memos[key] = null;
		markValueless(key, false);
		database.inputChanged();
	}

	override public function changedAt(database:QueryDatabase, key:Int):Int {
		// A read of a query on the stack is a cycle the reader's recomputation will meet: count it as changed.
		if (isActive(key))
			return database.revision;
		return ensure(database, key, false).changedAt;
	}

	override function eachRead(visit:(Int) -> Void):Void
		for (memo in memos)
			if (memo != null)
				for (read in memo.reads)
					visit(read);

	override public function sweep(since:Int):Int {
		if (compute == null)
			return 0;
		var dropped = 0;
		for (key in 0...memos.length) {
			var memo = memos[key];
			if (memo != null && memo.verifiedAt < since) {
				memos[key] = null;
				markValueless(key, false);
				dropped++;
			}
		}
		return dropped;
	}

	override function forgetComputedAfter(since:Int):Bool {
		var dropped = false;
		if (compute != null)
			for (key in 0...memos.length) {
				var memo = memos[key];
				if (memo != null && memo.computedAt > since) {
					memos[key] = null;
					markValueless(key, false);
					dropped = true;
				}
			}
		return dropped;
	}

	/**
	 * The memo of `key`, current at the database's revision. Without `needValue` (a reader verifying what it read), a memo loaded
	 * without its value is current when nothing it read changed; a read of the value computes it.
	 */
	function ensure(database:QueryDatabase, key:Int, needValue:Bool = true):Memo<V> {
		var memo = memoAt(key), revision = database.revision;
		if (memo != null && memo.verifiedAt == revision && !(needValue && lacksValue(key)))
			return memo;
		var computeValue = compute;
		if (computeValue == null) {
			if (memo == null || (needValue && lacksValue(key)))
				throw new compiler.core.InternalError("input " + describe(key) + " is read before it is set");
			memo.verifiedAt = revision;
			return memo;
		}
		if (memo != null && unchanged(database, key, memo)) {
			if (needValue && lacksValue(key))
				return recompute(database, key, memo, computeValue);
			memo.verifiedAt = revision;
			if (database.checkReuse && !lacksValue(key))
				checkReused(database, key, memo, computeValue);
			return memo;
		}
		return recompute(database, key, memo, computeValue);
	}

	/** Whether nothing `memo`'s computation read has changed since it was last verified. */
	function unchanged(database:QueryDatabase, key:Int, memo:Memo<V>):Bool {
		var reads = memo.reads, result = true;
		begin(database, key, false);
		try {
			for (read in reads)
				if (database.kindAt(QueryRead.kind(read)).changedAt(database, QueryRead.key(read)) > memo.verifiedAt) {
					result = false;
					break;
				}
		} catch (error:Exception) {
			end(database, key);
			throw error;
		}
		end(database, key);
		return result;
	}

	function recompute(database:QueryDatabase, key:Int, memo:Null<Memo<V>>,
			computeValue:(QueryDatabase, Int) -> V):Memo<V> {
		begin(database, key, true);
		var value;
		try
			value = computeValue(database, key)
		catch (error:Exception) {
			end(database, key);
			throw error;
		}
		var reads = end(database, key);
		if (reads == null)
			throw new compiler.core.InternalError("recomputing query frame did not record reads");
		database.countComputation();
		scratch.reset();
		digestValue(value, scratch);
		var revision = database.revision;
		if (memo == null) {
			var made = new Memo(value, scratch.first, scratch.second, revision, reads);
			placeMemo(key, made);
			return made;
		}
		memo.reads = reads;
		memo.verifiedAt = revision;
		memo.computedAt = revision;
		if (lacksValue(key)) {
			memo.value = value;
			markValueless(key, false);
		}
		// Early cutoff: an equal value keeps the old one and its revision, so readers verify without recomputing.
		if (memo.first != scratch.first || memo.second != scratch.second) {
			memo.value = value;
			memo.first = scratch.first;
			memo.second = scratch.second;
			memo.changedAt = revision;
		}
		return memo;
	}

	function checkReused(database:QueryDatabase, key:Int, memo:Memo<V>, computeValue:(QueryDatabase, Int) -> V):Void {
		begin(database, key, true);
		var fresh;
		try
			fresh = computeValue(database, key)
		catch (error:Exception) {
			end(database, key);
			throw error;
		}
		end(database, key);
		if (!sameValue(memo.value, fresh))
			throw new QueryReuseMismatch(describe(key));
	}

	/** Puts `key` on the stack; a computation records its reads, a verification records none. */
	function begin(database:QueryDatabase, key:Int, recording:Bool):Void {
		while (active.length <= key)
			active.push(false);
		active[key] = true;
		database.enter(index, key, recording);
	}

	function end(database:QueryDatabase, key:Int):Null<Array<Int>> {
		active[key] = false;
		return database.leaveWithReads();
	}

	inline function isActive(key:Int):Bool
		return key < active.length && active[key];

	inline function memoAt(key:Int):Null<Memo<V>>
		return key < memos.length ? memos[key] : null;

	override function releaseScratch():Void {
		super.releaseScratch();
		if (active.length > 0)
			active = [];
	}

	override public function memoryUsage():QueryKindMemory {
		var live = 0, bytes = memos.length * 8;
		for (memo in memos)
			if (memo != null) {
				live++;
				bytes += 48 + memo.reads.length * 4;
			}
		var vl = valueless;
		if (vl != null)
			bytes += vl.length;
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: memos.length,
			liveEntries: live,
			estimatedBytes: bytes,
			historyBytes: 0,
			scratchBytes: recordedScratchBytes() + active.length
		};
	}

	/** Holds `memo` for `key`, lengthening the table to it: keys are numbered across kinds, so a kind's are sparse. */
	function placeMemo(key:Int, memo:Memo<V>):Void {
		if (key >= memos.length)
			memos.resize(key + 1);
		memos[key] = memo;
		markValueless(key, false);
	}
}

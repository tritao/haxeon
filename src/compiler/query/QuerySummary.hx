package compiler.query;

import compiler.core.InternalError;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;
import std.collections.ReadonlyArray;

/**
 * A whole-program step's summary over per-key contributions (`docs/design/QUERY_ENGINE.md`, Whole-program steps): each
 * contributor, such as a function, names the keys it contributes (the closure types it makes, the array types it names), and
 * the summary holds which keys some contributor names. A reader reads one key (`has`), so a key that appears or goes changes
 * only that key's readers; or the whole set (`keys`), which changes with any of them.
 *
 * A stage gives every contributor's contribution in each run, between `open` and `close`. A contribution that is the array it
 * gave last run (a memo that held) costs nothing, and a changed one is applied key by key, so a run updates the summary in the
 * time of what changed. A contribution that is a function of a contributor's input alone (what a function names, by the
 * function's key) needs no memo: `holds` keeps it while the input has not changed since it was given. A contributor not given
 * in a run is retracted when it closes. The summary is read after `close`.
 *
 * As a read, key `k` is `k + 1`, and 0 is the whole set. Between runs the summary is settled (`QueryKindBase.changeIfVerified`):
 * the revision each read last changed at is in `changes`, which a verification reads without a call.
 *
 * A summary persisted (`persistAs`, ADR 0025 decision 9) writes its keys, each with the revision it last changed at, so the reads
 * of a loaded memo find theirs, and the contributions given or retracted since the last segment, each with what it was made from:
 * a restarted build holds a contribution while its function is the one the store holds, without reading the function again.
 */
class QuerySummary extends QueryKindBase {
	final keyName:Null<(Int) -> String>;

	/** How many contributions name each key. */
	final counts = new NarrowColumn();

	/**
	 * The contributions, each one's keys after their count, one after the other: a program's functions give a hundred thousand and
	 * more, most of a key or two. The one at 0 names nothing. A contribution replaced or retracted is garbage until `compact`.
	 */
	var pool = NarrowColumn.of([0], 1);

	var garbage = 0;

	/**
	 * By contributor, where its contribution starts in `pool` plus one (0 for none), the run that gave it, the revision it was given
	 * at (0 for none), and what it was given from (`holdsFrom`).
	 */
	final pooledAt = new NarrowColumn();

	final givenIn = new NarrowColumn();

	final givenAt = new NarrowColumn();

	final givenFrom = new NarrowColumn();

	var contributors = 0;
	var run = 0;
	var given = 0;
	var opened = false;

	/** By key, the last replacement whose old contribution names it (`replace`). */
	var inOld = new NarrowColumn();

	var replacement = 0;

	/** By contributor, the revision its contribution was retracted at, 0 while it has one: a segment writes a retraction. */
	final retractedAt = new NarrowColumn();

	/** One more than the largest key a contribution named: the keys a segment writes. */
	var keyLimit = 0;

	/**
	 * How a store names contributors (the kind's key identity), keys and their items, and what a contribution was made from; null
	 * when not persisted.
	 */
	var writeKey:Null<(Int, compiler.query.QueryStore.QueryStoreWriter) -> Void> = null;

	var readKey:Null<(compiler.query.QueryStore.QueryStoreReader) -> Int> = null;
	var writeItem:Null<(Int, compiler.query.QueryStore.QueryStoreWriter) -> Void> = null;
	var readItem:Null<(Int, compiler.query.QueryStore.QueryStoreReader) -> Void> = null;
	var writeFrom:Null<(Int, compiler.query.QueryStore.QueryStoreWriter) -> Void> = null;
	var readFrom:Null<(compiler.query.QueryStore.QueryStoreReader) -> Int> = null;
	var requiredStoreTable:Null<compiler.query.QueryStore.QueryObjectTable> = null;

	override function supportsLazyLoad():Bool
		return true;

	override function requiredTable():Null<compiler.query.QueryStore.QueryObjectTable>
		return requiredStoreTable;

	override function needsAllTables():Bool
		return writeKey != null && requiredStoreTable == null;

	override function finishLoad():Void
		settled = !opened;

	/** While a segment loads: by the key it wrote, this process's key, and the revision the key changed at. */
	var loadedKeys:Array<Int> = [];

	var loadedChanges:Array<Int> = [];
	var loadedWhole = 0;

	/** How many contributions were applied key by key since the summary was made: those that were not the ones kept. */
	public var replaced(default, null) = 0;

	public function new(name:String, ?keyName:(Int) -> String) {
		super(name);
		this.keyName = keyName;
		changes.push(0);
		settled = true;
	}

	/**
	 * Writes the summary to a store: contributors by `contributors`; a key by `writeKey`, read back as this process's key by `readKey`
	 * while the segment's keys load; what the key stands for by `writeItem`, read back by `readItem` with the memos, once the
	 * segment's tables are loaded; and what a contribution was made from by `writeFrom`, read back by `readFrom` (0 for what this
	 * process lacks).
	 */
	public function persistAs(contributors:compiler.query.QueryStore.QueryKeyIdentity,
			@:escaping writeKey:(Int, compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readKey:(compiler.query.QueryStore.QueryStoreReader) -> Int,
			@:escaping writeItem:(Int, compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readItem:(Int, compiler.query.QueryStore.QueryStoreReader) -> Void,
			@:escaping writeFrom:(Int, compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readFrom:(compiler.query.QueryStore.QueryStoreReader) -> Int,
			?table:compiler.query.QueryStore.QueryObjectTable):QuerySummary {
		keyIdentity = contributors;
		this.writeKey = writeKey;
		this.readKey = readKey;
		this.writeItem = writeItem;
		this.readItem = readItem;
		this.writeFrom = writeFrom;
		this.readFrom = readFrom;
		this.requiredStoreTable = table;
		return this;
	}

	/** Starts a run of contributions. A run left open by a build that stopped is started again: what it gave stays given. */
	public function open(database:QueryDatabase):Void {
		ensureLoaded();
		opened = true;
		settled = false;
		run++;
		given = 0;
	}

	/** Whether the contribution at `at` in the pool names `keys`, in their order. */
	function names(at:Int, keys:ReadonlyArray<Int>):Bool {
		if (pool[at] != keys.length)
			return false;
		for (index in 0...keys.length)
			if (pool[at + 1 + index] != keys[index])
				return false;
		return true;
	}

	/** Puts a contribution of `keys` in the pool; returns where. */
	function keep(keys:ReadonlyArray<Int>):Int {
		if (keys.length == 0)
			return 0;
		var at = pool.length;
		pool.push(keys.length);
		for (key in keys)
			pool.push(key);
		return at;
	}

	/** The keys of the contribution at `at` in the pool. */
	function keysAt(at:Int):Array<Int>
		return [for (index in at + 1...at + 1 + pool[at]) pool[index]];

	/** Copies the contributions into a pool of their own, without the garbage. */
	function compact():Void {
		var before = pool, kept = new NarrowColumn();
		kept.reserve(before.length - garbage);
		kept.push(0);
		for (contributor in 0...pooledAt.length) {
			var at = pooledAt[contributor] - 1;
			if (at <= 0)
				continue;
			pooledAt[contributor] = kept.length + 1;
			for (index in at...at + 1 + before[at])
				kept.push(before[index]);
		}
		pool = kept;
		garbage = 0;
	}

	/**
	 * Gives `contributor`'s contribution: the keys it names, which are copied. The same keys as last run are the same
	 * contribution. `from`, when not 0, names what it was made of (`holdsFrom`).
	 */
	public function contribute(database:QueryDatabase, contributor:Int, keys:ReadonlyArray<Int>,
			from = 0):Void {
		if (!opened)
			throw new InternalError("summary " + kindName + " takes contributions only while open");
		if (contributor >= givenIn.length) {
			var length = contributor + 1 + (contributor >> 1);
			givenIn.extend(length);
			givenAt.extend(length);
			givenFrom.extend(length);
			retractedAt.extend(length);
			pooledAt.extend(length);
		}
		markGiven(contributor);
		givenAt[contributor] = database.revision;
		givenFrom[contributor] = from;
		var old = pooledAt[contributor] - 1;
		if (old >= 0 && names(old, keys))
			return;
		if (old < 0)
			contributors++;
		var now = keep(keys);
		pooledAt[contributor] = now + 1;
		replace(database.revision, old, now);
	}

	/**
	 * Keeps `contributor`'s contribution in this run, as if given again, when it was given from what `input` holds for the same key
	 * as it stands now: that has not changed since. Brings `input`'s key up to date. A stage whose contributions are each made of
	 * its input this way makes and gives one only where this is false; with `--check-reuse` it makes every one and compares.
	 */
	public function holds(database:QueryDatabase, contributor:Int, input:QueryKindBase):Bool {
		if (!opened)
			throw new InternalError("summary " + kindName + " takes contributions only while open");
		if (contributor >= givenAt.length)
			return false;
		var at = givenAt[contributor];
		if (at == 0)
			return false;
		var read = input.readOf(contributor);
		if (read < 0)
			return false;
		var change = input.changeIfVerified(read, database.revision);
		if (change < 0)
			change = input.changedAt(database, read);
		if (change > at)
			return false;
		markGiven(contributor);
		return true;
	}

	/**
	 * Keeps `contributor`'s contribution in this run, as if given again, when it was given from `from` (`contribute`), a number
	 * that names what it is made of, such as the version of the function it was read from (`IrFunction.version`).
	 */
	public function holdsFrom(database:QueryDatabase, contributor:Int, from:Int):Bool {
		if (!opened)
			throw new InternalError("summary " + kindName + " takes contributions only while open");
		if (from == 0 || contributor >= givenFrom.length || givenFrom[contributor] != from || givenAt[contributor] == 0)
			return false;
		markGiven(contributor);
		return true;
	}

	/** Whether `contributor` already holds a contribution made from `from` (outside `open`/`close`). */
	public inline function hasFrom(contributor:Int, from:Int):Bool
		return from != 0 && contributor < givenFrom.length && givenFrom[contributor] == from
			&& givenAt[contributor] != 0;

	/**
	 * Updates a single existing contributor in place (outside `open`/`close`) when the set of contributors is unchanged:
	 * keeps its contribution when `from` matches, else replaces it with `keys`.
	 */
	public function updateExisting(database:QueryDatabase, contributor:Int, keys:ReadonlyArray<Int>,
			from:Int):Void {
		ensureLoaded();
		if (opened)
			throw new InternalError("summary " + kindName + " cannot updateExisting while open");
		if (hasFrom(contributor, from))
			return;
		if (contributor >= givenIn.length) {
			var length = contributor + 1 + (contributor >> 1);
			givenIn.extend(length);
			givenAt.extend(length);
			givenFrom.extend(length);
			retractedAt.extend(length);
			pooledAt.extend(length);
		}
		givenAt[contributor] = database.revision;
		givenFrom[contributor] = from;
		var old = pooledAt[contributor] - 1;
		if (old >= 0 && names(old, keys))
			return;
		if (old < 0)
			contributors++;
		var now = keep(keys);
		pooledAt[contributor] = now + 1;
		replace(database.revision, old, now);
	}

	/** The contribution `contributor` gave last, or null. */
	public function contribution(contributor:Int):Null<ReadonlyArray<Int>> {
		ensureLoaded();
		var at = contributor < pooledAt.length ? pooledAt[contributor] - 1 : -1;
		return at < 0 ? null : keysAt(at);
	}

	inline function markGiven(contributor:Int):Void {
		if (givenIn[contributor] == run)
			throw new InternalError("summary " + kindName + " is given contributor " + contributor
				+ " twice in one run");
		givenIn[contributor] = run;
		given++;
	}

	/** Ends the run: the contributors it did not give are retracted. `--check-reuse` counts keys again from the contributions. */
	public function close(database:QueryDatabase):Void {
		if (!opened)
			throw new InternalError("summary " + kindName + " is closed without being open");
		if (given < contributors)
			for (contributor in 0...pooledAt.length) {
				var old = pooledAt[contributor] - 1;
				if (old >= 0 && givenIn[contributor] != run) {
					pooledAt[contributor] = 0;
					givenAt[contributor] = 0;
					givenFrom[contributor] = 0;
					retractedAt[contributor] = database.revision;
					contributors--;
					replace(database.revision, old, -1);
				}
			}
		opened = false;
		settled = true;
		if (database.checkReuse)
			checkCounts();
	}

	/** Whether some contributor names `key`, recorded as a read of that key. */
	public function has(database:QueryDatabase, key:Int):Bool {
		ensureLoaded();
		readable();
		if (key >= keyLimit)
			keyLimit = key + 1;
		database.record(this, key + 1);
		return key < counts.length && counts[key] > 0;
	}

	/**
	 * The keys some contributor names, in key order, recorded as a read of the whole set. Keys that are interned ids (`IrSymbol`,
	 * `IrTypeIds`) must not decide the order of what a stage outputs: it orders them as the program does.
	 */
	public function keys(database:QueryDatabase):Array<Int> {
		ensureLoaded();
		readable();
		database.record(this, 0);
		return [for (key in 0...counts.length) if (counts[key] > 0) key];
	}

	override public function changedAt(database:QueryDatabase, key:Int):Int {
		ensureLoaded();
		readable();
		return key < changes.length ? changes[key] : 0;
	}

	override public function describe(key:Int):String
		return kindName + "(" + (key == 0 ? "all" : keyName == null ? Std.string(key - 1) : keyName(key - 1)) + ")";

	override public function memoryUsage():compiler.query.QueryMemoryClass.QueryKindMemory {
		var bytes = counts.bytes() + changes.bytes() + givenIn.bytes() + givenAt.bytes() + givenFrom.bytes()
			+ retractedAt.bytes() + pooledAt.bytes() + pool.bytes();
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: pooledAt.length,
			liveEntries: contributors,
			estimatedBytes: bytes,
			historyBytes: 0,
			scratchBytes: recordedScratchBytes() + inOld.bytes()
		};
	}

	override function releaseScratch():Void {
		super.releaseScratch();
		if (garbage > pool.length >> 2)
			compact();
		pool.narrow();
		pooledAt.narrowTo(pool.length);
		counts.narrow();
		givenIn.narrow();
		givenAt.narrow();
		givenFrom.narrow();
		retractedAt.narrow();
		if (inOld.length > 0) {
			inOld = new NarrowColumn();
			replacement = 0;
		}
	}

	/** `releaseScratch` for what contributions were made of (`holdsFrom`), given the greatest number the runs so far can have named. */
	public function narrowFrom(most:Int):Void
		givenFrom.narrowTo(most);

	inline function readable():Void
		if (opened)
			throw new InternalError("summary " + kindName + " is read while its contributions are open");

	/**
	 * Replaces the contribution at `old` in the pool with the one at `now` (either -1 for none): a key whose count leaves or reaches
	 * 0 changes. The old one is garbage after.
	 */
	function replace(revision:Int, old:Int, now:Int):Void {
		replaced++;
		var pool = this.pool,
			oldFrom = old + 1,
			oldTo = old < 0 ? 0 : oldFrom + pool[old],
			nowFrom = now + 1,
			nowTo = now < 0 ? 0 : nowFrom + pool[now];
		var marks = inOld.length != 0 || oldTo - oldFrom > 16;
		if (marks)
			inOld.extend(counts.length);
		var mark = marks ? ++replacement : 0;
		for (index in oldFrom...oldTo) {
			var key = pool[index];
			counts[key]--;
			if (marks)
				inOld[key] = mark;
		}
		for (index in nowFrom...nowTo) {
			var key = pool[index];
			if (key >= keyLimit)
				keyLimit = key + 1;
			if (key >= counts.length) {
				var length = key + 1 + (key >> 1);
				counts.extend(length);
				changes.extend(length + 1);
				if (marks)
					inOld.extend(length);
			}
			if (counts[key]++ == 0 && !(marks ? inOld[key] == mark : containsKey(oldFrom, oldTo, key)))
				changed(key, revision);
		}
		for (index in oldFrom...oldTo) {
			var key = pool[index];
			if (counts[key] == 0)
				changed(key, revision);
		}
		if (old > 0)
			garbage += oldTo - old;
	}

	/** Whether the pool holds `target` between `from` and `to`. */
	function containsKey(from:Int, to:Int, target:Int):Bool {
		for (index in from...to)
			if (pool[index] == target)
				return true;
		return false;
	}

	override function changedSince(since:Int):Bool {
		if (pendingDatabase != null || writeKey == null)
			return false;
		for (contributor in 0...givenAt.length)
			if (givenAt[contributor] > since || retractedAt[contributor] > since)
				return true;
		return false;
	}

	/** By key, whether the next segment, a whole one, names it (`forgetUnread`); null for every key. */
	var writtenOnly:Null<std.bytes.Bytes> = null;

	/** Leaves out of the store written next the keys no contribution names and no memo reads. */
	override function forgetUnread(database:QueryDatabase):Void {
		var named = std.bytes.Bytes.alloc(keyLimit);
		for (key in 0...keyLimit)
			if (key < counts.length && counts[key] > 0)
				named.set(key, 1);
		database.eachReadOf(this, read -> if (read > 0 && read <= keyLimit) named.set(read - 1, 1));
		writtenOnly = named;
	}

	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {
		var identity = keyIdentity, writeKey = this.writeKey, writeItem = this.writeItem, writeFrom = this.writeFrom;
		if (identity == null || writeKey == null || writeItem == null || writeFrom == null)
			return;
		// Every key, with the revision it changed at: the reads of the memos a segment holds name keys by these places.
		output.int(keyLimit);
		// One nothing names (`forgetUnread`) keeps its place and says nothing.
		var only = since == 0 ? writtenOnly : null;
		writtenOnly = null;
		for (key in 0...keyLimit) {
			var named = only == null || only.get(key) != 0;
			output.flag(named);
			if (!named)
				continue;
			writeKey(key, output);
			output.int(changes[key + 1]);
		}
		output.int(changes[0]);
		for (key in 0...keyLimit)
			if (only == null || only.get(key) != 0)
				writeItem(key, output);
		// A whole store has no earlier segment whose contributions a retraction would take back.
		var written = [
			for (contributor in 0...givenAt.length)
				if (givenAt[contributor] > since || (since == 0 && pooledAt[contributor] != 0)
				|| (since != 0 && retractedAt[contributor] > since && pooledAt[contributor] == 0)) contributor
		];
		output.int(written.length);
		for (contributor in written) {
			identity.write(contributor, output);
			var keptAt = pooledAt[contributor] - 1;
			if (keptAt < 0) {
				output.int(-1);
				continue;
			}
			var keys = keysAt(keptAt);
			output.int(keys.length);
			output.ints(keys, 0, keys.length);
			output.int(givenAt[contributor]);
			writeFrom(givenFrom[contributor], output);
		}
	}

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void {
		var readKey = this.readKey;
		if (readKey == null)
			throw new InternalError("summary " + kindName + " is not persisted");
		loadedKeys = [];
		loadedChanges = [];
		for (_ in 0...input.count()) {
			var named = input.flag();
			loadedKeys.push(named ? readKey(input) : -1);
			loadedChanges.push(named ? input.int() : 0);
		}
		loadedWhole = input.int();
		loadedMemosAt = input.tell();
	}

	override function captureKeyState():compiler.query.QueryKind.QueryKeyState
		return new compiler.query.QueryKind.QueryKeyState(loadedKeys, loadedMemosAt, loadedChanges, loadedWhole);

	override function restoreKeyState(state:compiler.query.QueryKind.QueryKeyState):Void {
		loadedKeys = state.keys;
		loadedChanges = state.changes;
		loadedWhole = state.whole;
		loadedMemosAt = state.memosAt;
	}

	override function loadedRead(saved:Int):Int {
		if (saved == 0)
			return 0;
		var at = saved - 1;
		return at < loadedKeys.length && loadedKeys[at] >= 0 ? loadedKeys[at] + 1 : -1;
	}

	/** Takes the segment's contributions, in place of what an earlier segment gave for the same contributors, then its revisions. */
	override function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {
		var identity = keyIdentity, readItem = this.readItem, readFrom = this.readFrom;
		if (identity == null || readItem == null || readFrom == null)
			throw new InternalError("summary " + kindName + " is not persisted");
		input.seek(loadedMemosAt);
		for (key in loadedKeys)
			if (key >= 0)
				readItem(key, input);
		// The revisions a contribution changes keys at here are replaced by those the segment holds, below.
		var revision = 0;
		var entryCount = input.int();
		if (entryCount > givenIn.length) {
			var length = entryCount + (entryCount >> 4);
			givenIn.extend(length);
			givenAt.extend(length);
			givenFrom.extend(length);
			retractedAt.extend(length);
			pooledAt.extend(length);
		}
		var names = identity.names;
		var pages = names != null ? input.resolvePages(names) : null;
		var loadedKeys = this.loadedKeys, loadedKeyCount = loadedKeys.length;
		for (_ in 0...entryCount) {
			var contributor = names != null && pages != null ? input.namedWithPages(names,
				pages) : identity.read(input),
				count = input.int();
			var now = -1, at = 0, from = 0;
			if (count == 0) {
				now = 0;
				at = input.int();
				from = readFrom(input);
			} else if (count > 0) {
				now = pool.length;
				pool.push(count);
				for (_ in 0...count) {
					var saved = input.int();
					if (saved < 0 || saved >= loadedKeyCount || loadedKeys[saved] < 0)
						throw new InternalError("summary " + kindName + " names a key its segment does not hold");
					pool.push(loadedKeys[saved]);
				}
				at = input.int();
				from = readFrom(input);
			}
			if (contributor < 0) {
				if (count > 0)
					garbage += count + 1;
				continue;
			}
			if (contributor >= givenIn.length) {
				var length = contributor + 1 + (contributor >> 1);
				givenIn.extend(length);
				givenAt.extend(length);
				givenFrom.extend(length);
				retractedAt.extend(length);
				pooledAt.extend(length);
			}
			var old = pooledAt[contributor] - 1;
			if (old < 0 && now < 0)
				continue;
			if (old < 0)
				contributors++;
			else if (now < 0)
				contributors--;
			pooledAt[contributor] = now + 1;
			givenAt[contributor] = now < 0 ? 0 : at;
			givenFrom[contributor] = now < 0 ? 0 : from;
			retractedAt[contributor] = 0;
			if (old >= 0 || count > 0)
				replace(revision, old, now);
		}
		// The revisions the keys changed at in the process that wrote the segment, which the readers it holds were verified against.
		for (index in 0...loadedKeys.length) {
			var key = loadedKeys[index];
			if (key < 0)
				continue;
			if (key >= keyLimit)
				keyLimit = key + 1;
			if (key + 1 >= changes.length) {
				// By half again, as the keys come in any order: not a copy of the columns for each.
				var length = key + 1 + (key >> 1);
				counts.extend(length);
				changes.extend(length + 1);
				inOld.extend(length);
			}
			changes[key + 1] = loadedChanges[index];
		}
		changes[0] = loadedWhole;
	}

	override function endSegment():Void {
		loadedKeys = [];
		loadedChanges = [];
	}

	inline function changed(key:Int, revision:Int):Void {
		changes[key + 1] = revision;
		changes[0] = revision;
	}

	function checkCounts():Void {
		var expected:Array<Int> = [];
		QueryRead.extend(expected, counts.length);
		for (at in pooledAt)
			if (at != 0)
				for (key in keysAt(at - 1))
					if (key < expected.length)
						expected[key]++;
					else
						throw new InternalError("--check-reuse: summary " + kindName
							+ " has a contribution naming a key it never counted: a contribution changed after it was given");
		for (key in 0...counts.length)
			if (counts[key] != expected[key])
				throw new InternalError("--check-reuse: summary " + describe(key + 1) + " counts " + counts[key]
					+ " contributions, but they name it " + expected[key]
					+ " times: a contribution changed after it was given");
	}
}

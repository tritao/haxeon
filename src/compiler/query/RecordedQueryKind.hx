package compiler.query;

import compiler.core.ColdIntPool;
import compiler.core.IntColumn;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;

/** A result a stage computed outside the database (`RecordedQueryKind`): the revision it was computed at and what it read. */
class RecordedResult {
	/** It is current while nothing it read changed after this revision. */
	public final revision:Int;

	/** Backing `IntColumn` chunk holding this result's reads (and optional trailing slices in subclasses); null when empty. */
	var readsChunk:Null<IntColumn>;

	var readsStart:Int;
	var readsCount:Int;

	public function new(revision:Int, reads:Array<Int>, ?pool:ColdIntPool) {
		this.revision = revision;
		var count = reads.length;
		this.readsCount = count;
		if (count == 0) {
			this.readsChunk = null;
			this.readsStart = 0;
		} else if (pool != null) {
			pool.appendArray(reads);
			this.readsChunk = pool.lastChunk;
			this.readsStart = pool.lastStart;
		} else {
			this.readsChunk = IntColumn.of(reads);
			this.readsStart = 0;
		}
	}

	function initSlice(chunk:Null<IntColumn>, start:Int, count:Int):Void {
		readsChunk = chunk;
		readsStart = start;
		readsCount = count;
	}

	/** Number of recorded reads. */
	public var readCount(get, never):Int;

	inline function get_readCount():Int
		return readsCount;

	/** Read `index` (`0 <= index < readCount`). */
	public inline function readAt(index:Int):Int
		return (cast readsChunk:IntColumn)[readsStart + index];

	/** Whether `target` appears among the recorded reads. */
	public function containsRead(target:Int):Bool {
		var chunk = readsChunk;
		if (chunk == null)
			return false;
		var start = readsStart, end = start + readsCount;
		for (i in start...end)
			if (chunk[i] == target)
				return true;
		return false;
	}

	/** Writes the recorded reads to `output`. */
	public function writeReads(output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var chunk = readsChunk;
		if (chunk != null && readsCount > 0)
			output.column(chunk, readsStart, readsCount);
	}

	/** Copies the recorded reads into a fresh `Array<Int>`. */
	public function readsArray():Array<Int> {
		var count = readsCount, chunk = readsChunk;
		if (count == 0 || chunk == null)
			return [];
		var out:Array<Int> = [];
		out.resize(count);
		var start = readsStart;
		for (i in 0...count)
			out[i] = chunk[start + i];
		return out;
	}

	/** Moves a standalone `IntColumn` backing into `pool`, releasing the temporary block immediately. */
	@:allow(compiler.query.RecordedQueryKind)
	function packInto(pool:ColdIntPool):Void {
		var chunk = readsChunk, total = packedLength();
		if (chunk == null || total == 0 || pool.owns(chunk))
			return;
		pool.appendSlice(chunk, readsStart, total);
		readsChunk = pool.lastChunk;
		readsStart = pool.lastStart;
		chunk.release();
	}

	function packedLength():Int
		return readsCount;

	/** Whether `other` read the same, as sets: a process that numbers the keys otherwise lists them in another order. */
	public inline function sameReadsAs(other:RecordedResult):Bool
		return sameSliceSet(readsChunk, readsStart, readsCount, other.readsChunk, other.readsStart, other.readsCount);

	/** Whether `other` holds the exact same reads in the exact same order. */
	public function sameReadsOrdered(other:RecordedResult):Bool {
		if (readsCount != other.readsCount)
			return false;
		if (readsCount == 0)
			return true;
		var left = readsChunk, right = other.readsChunk;
		if (left == null || right == null)
			return left == right;
		if (left == right && readsStart == other.readsStart)
			return true;
		var ls = readsStart, rs = other.readsStart;
		for (i in 0...readsCount)
			if (left[ls + i] != right[rs + i])
				return false;
		return true;
	}

	/** Whether two `IntColumn` slices hold the same numbers, each in any order. */
	public static function sameSliceSet(left:Null<IntColumn>, leftStart:Int, leftCount:Int,
			right:Null<IntColumn>, rightStart:Int, rightCount:Int):Bool {
		if (leftCount != rightCount)
			return false;
		if (leftCount == 0)
			return true;
		if (left == null || right == null)
			return false;
		if (left == right && leftStart == rightStart)
			return true;
		var index = 0;
		while (index < leftCount && left[leftStart + index] == right[rightStart + index])
			index++;
		if (index == leftCount)
			return true;
		var rem = leftCount - index;
		var sortedLeft:Array<Int> = [], sortedRight:Array<Int> = [];
		sortedLeft.resize(rem);
		sortedRight.resize(rem);
		for (i in 0...rem) {
			sortedLeft[i] = left[leftStart + index + i];
			sortedRight[i] = right[rightStart + index + i];
		}
		sortedLeft.sort(compareInts);
		sortedRight.sort(compareInts);
		for (at in 0...rem)
			if (sortedLeft[at] != sortedRight[at])
				return false;
		return true;
	}

	/** Whether two lists hold the same numbers, each list's in any order. */
	public static function sameSet(left:Array<Int>, right:Array<Int>):Bool {
		if (left.length != right.length)
			return false;
		var index = 0;
		while (index < left.length && left[index] == right[index])
			index++;
		if (index == left.length)
			return true;
		var sortedLeft = left.slice(index), sortedRight = right.slice(index);
		sortedLeft.sort(compareInts);
		sortedRight.sort(compareInts);
		for (at in 0...sortedLeft.length)
			if (sortedLeft[at] != sortedRight[at])
				return false;
		return true;
	}

	static function compareInts(left:Int, right:Int):Int
		return left < right ? -1 : left > right ? 1 : 0;
}

/**
 * A kind whose results a stage computes outside the database, in its own order, and keeps with the reads it recorded
 * (`QueryDatabase.beginRecording`), or that are set from outside with the keys they go through. A result has no digest of its
 * own: it changed when it last changed itself or when anything it read changed, transitively, so its readers get no early
 * cutoff. Results that read each other are one component (Tarjan's algorithm, without recursion, since chains can be long),
 * and every member changed when the latest of them did: such results come from one computation, whose order of reads is the
 * stage's.
 *
 * A build writes its results in a transaction (`write`): the database commits them when the build is taken (`QueryDatabase.commit`),
 * and a build that is not taken leaves them to be undone, as is every commit after a state the session returns to
 * (`QueryDatabase.rollBack`). The results describe what the taken state holds (the typed bodies a unit's reads are of), so they
 * must be that state's, not a rejected build's.
 *
 * A subclass gives each key's own change and its reads (by default its result's). A read goes through all of what it reads: a key
 * that is read for a part of another (a declaration naming a type reads only the type's kind) is a key of its own, whose reads are
 * that part (`compiler.semantic.DeclarationFacts.FactAspect.TypeKind`).
 *
 * Who read what is an index the kind keeps with its results, for a subclass that groups them (`readerGroup`): finding the few
 * results that read a change by their reads would visit every result. By group, a filter of the reads its members recorded
 * (`ReadFilter`), and, for a read of a key of this kind that has a result of its own (`readsResult`), the exact keys whose results
 * read it. `write` and a load (`restoreResult`) add a result's reads, and neither forgets any: undoing a write restores a result
 * whose reads were added when it was written, so the index answers for every result held, one a rollback restores among them
 * (`readersOf`).
 */
class RecordedQueryKind extends QueryKindBase {
	/** The database the kind is registered in, whose revision its walks are memoized for. */
	public final database:QueryDatabase;

	/** The latest change of each key and of what it reads, for the revision in `effectiveIn` (sparse until dense). */
	var effective:Array<Int> = [];

	var effectiveIn:Array<Int> = [];
	var effectiveSparse:Null<Map<Int, Int>> = null;
	var effectiveSparseRevision = 0;
	var effectiveSparseCount = 0;

	/** Each key's result as written so far (`write`), committed or not; null for none. */
	var results:Array<Null<RecordedResult>> = [];

	/** Shared chunked integer pool holding the packed reads of all results in this kind, moved to `ColdArena` at idle. */
	final readPool = new ColdIntPool();

	/**
	 * By key, the revision its result was last written, dropped or undone at, 0 for none since the kind was made or loaded: what a
	 * store's next segment writes (`storedSince`). A load restores what the store holds, so it writes nothing here.
	 */
	var writtenAt = new NarrowColumn();

	// What undoes each write, oldest first: the commit that took it (`OPEN` while none has), its key and the result it replaced.
	var undoCommits:Array<Int> = [];
	var undoKeys:Array<Int> = [];
	var undoResults:Array<Null<RecordedResult>> = [];

	static inline final OPEN = 0x7FFFFFFF;

	function new(name:String, database:QueryDatabase) {
		super(name);
		this.database = database;
	}

	/** `key`'s result, or null for none. */
	public inline function result(key:Int):Null<RecordedResult> {
		ensureLoaded();
		return key < results.length ? results[key] : null;
	}

	/** Every key that has a result is below this. */
	public var resultLimit(get, never):Int;

	inline function get_resultLimit():Int {
		ensureLoaded();
		return results.length;
	}

	/** Calls `each` with every result held: each key's as written so far, then each that undoing a write would restore. */
	public function forEachResult(each:(key:Int, result:RecordedResult) -> Void):Void {
		ensureLoaded();
		for (key in 0...results.length) {
			var held = results[key];
			if (held != null)
				each(key, held);
		}
		for (index in 0...undoResults.length) {
			var held = undoResults[index];
			if (held != null)
				each(undoKeys[index], held);
		}
	}

	/** Sets `key`'s result as a store held it, outside any build's transaction: no rollback undoes what a load restored. */
	function restoreResult(key:Int, result:Null<RecordedResult>):Void {
		if (result != null)
			result.packInto(readPool);
		while (results.length <= key)
			results.push(null);
		indexReads(key, results[key], result);
		results[key] = result;
	}

	/** Sets `key`'s result, or removes it (null), in the transaction of the build in progress. */
	public function write(key:Int, result:Null<RecordedResult>):Void {
		ensureLoaded();
		if (result != null)
			result.packInto(readPool);
		while (results.length <= key)
			results.push(null);
		var before = results[key];
		undoCommits.push(OPEN);
		undoKeys.push(key);
		undoResults.push(before);
		results[key] = result;
		indexReads(key, before, result);
		// Only compare a result with a store that actually holds it. Before the first save, or
		// once this key is already due in the next segment, validating the old reads buys nothing.
		var saved = database.savedAt;
		if (before == null || result == null ? before != result : saved == 0 || writtenRevision(key) > saved
			|| !sameStored(before, result))
			written(key);
	}

	/** Whether a store holds `before` and `after` alike: writing one over the other leaves a store's segment as it is. */
	function sameStored(before:RecordedResult, after:RecordedResult):Bool
		return before == after;

	function written(key:Int):Void {
		while (writtenAt.length <= key)
			writtenAt.push(0);
		writtenAt[key] = database.revision;
	}

	/** The revision `key`'s result was last written, dropped or undone at (`writtenAt`); 0 for none since the kind was made or loaded. */
	public inline function writtenRevision(key:Int):Int
		return key < writtenAt.length ? writtenAt[key] : 0;

	/** Whether a result was written, dropped or undone after revision `since`: a store's next segment holds it (`storedSince`). */
	function writtenSince(since:Int):Bool {
		for (at in writtenAt)
			if (at > since)
				return true;
		return false;
	}

	override function eachRead(visit:(Int) -> Void):Void
		forEachResult((_, held) -> for (i in 0...held.readCount) visit(held.readAt(i)));

	/**
	 * The keys a store's segment holds results of, in order: every key with a result for a whole store (`since` 0), else every key
	 * written, dropped or undone after revision `since`, whose result a segment writes, or writes as dropped.
	 */
	function storedSince(since:Int):Array<Int> {
		ensureLoaded();
		return since == 0 ? [for (key in 0...results.length) if (results[key] != null) key] : [
			for (key in 0...writtenAt.length) if (writtenAt[key] > since) key
		];
	}

	/** Calls `each` with every key the build in progress wrote (`write`) and the result it had before, in write order. */
	public function forEachOpenWrite(each:(key:Int, before:Null<RecordedResult>) -> Void):Void {
		ensureLoaded();
		var index = undoCommits.length;
		while (index > 0 && undoCommits[index - 1] == OPEN)
			index--;
		for (open in index...undoCommits.length)
			each(undoKeys[open], undoResults[open]);
	}

	override function commitWrites(commit:Int):Void {
		var index = undoCommits.length - 1;
		while (index >= 0 && undoCommits[index] == OPEN) {
			undoCommits[index] = commit;
			index--;
		}
	}

	override function undoesResultsAfter(commit:Int):Bool
		return undoCommits.length > 0 && undoCommits[undoCommits.length - 1] > commit;

	/**
	 * Undoes the writes after `commit`, at the revision the rollback started (`QueryDatabase.rollBack`): a result undone is written
	 * again by a store's next segment, which may hold the one undone.
	 */
	override function undoAfter(commit:Int):Void {
		var index = undoCommits.length;
		while (index > 0 && undoCommits[index - 1] > commit) {
			index--;
			var key = undoKeys[index];
			touchGroups(results[key], undoResults[index]);
			results[key] = undoResults[index];
			written(key);
		}
		if (index == undoCommits.length)
			return;
		undoCommits.resize(index);
		undoKeys.resize(index);
		undoResults.resize(index);
	}

	override function forgetUndo(through:Int):Void {
		var count = 0;
		while (count < undoCommits.length && undoCommits[count] <= through)
			count++;
		if (count == 0)
			return;
		undoCommits.splice(0, count);
		undoKeys.splice(0, count);
		undoResults.splice(0, count);
	}

	/** Which results may have read a key, by group (`readerGroup`). */
	final readers = new ReadFilter();

	/** A summary of a group's current records must also notice replacements with identical reads,
	 * moves, removals and rollback. Filter membership alone is deliberately conservative. */
	final groupVersions:Array<Int> = [];

	inline function groupVersion(group:Int):Int
		return group < groupVersions.length ? groupVersions[group] : 0;

	function touchGroup(group:Int):Void {
		if (group < 0)
			return;
		while (groupVersions.length <= group)
			groupVersions.push(0);
		groupVersions[group]++;
	}

	function touchGroups(before:Null<RecordedResult>, after:Null<RecordedResult>):Void {
		if (before != null)
			touchGroup(readerGroup(before));
		if (after != null)
			touchGroup(readerGroup(after));
	}

	/** By a key with a result of its own (`readsResult`), the keys whose results read it, each once. */
	final resultReaders:Map<Int, Array<Int>> = [];

	/** The group of the readers' index `result` is in, a number from 0 up; -1 for a kind that keeps no index. */
	function readerGroup(result:RecordedResult):Int
		return -1;

	/** Whether `key` has a result of its own, whose readers the index keeps exactly (`resultReaders`) rather than in a filter. */
	function readsResult(key:Int):Bool
		return false;

	/** Every key and every read of this kind is below this, for sizing the filters (`ReadFilter.rebuild`). */
	function keyLimit():Int
		return results.length;

	/** Adds what `key`'s result `after` read to the index, where its result `before` did not. */
	function indexReads(key:Int, before:Null<RecordedResult>, after:Null<RecordedResult>):Void {
		var oldGroup = before == null ? -1 : readerGroup(before), group = after == null ? -1 : readerGroup(after);
		if (oldGroup != group)
			touchGroup(oldGroup);
		if (after == null || group < 0)
			return;
		touchGroup(group);
		var sameGroup = oldGroup == group,
			sameReads = before != null && before.sameReadsAs(after);
		// A result written again to the same reads adds nothing the index does not hold.
		if (!sameGroup || !sameReads)
			readers.add(group, key, after, sameGroup);
		if (sameReads)
			return;
		for (i in 0...after.readCount) {
			var read = after.readAt(i);
			if (QueryRead.kind(read) == index && readsResult(QueryRead.key(read))) {
				var target = QueryRead.key(read), list = resultReaders.get(target);
				if (list == null)
					resultReaders.set(target, [key]);
				else if (list.indexOf(key) < 0)
					list.push(key);
			}
		}
	}

	/**
	 * The keys with results that may have read one of `changes`, keys of this kind, themselves or through what they read (a result
	 * reading another's key), in key order: among them is every result a change made stale. A key with a result that read a change
	 * changed itself, for the results that read it, which the exact edges give (`resultReaders`); the filters give the readers of
	 * every other key, each checked against its result's reads.
	 */
	public function readersOf(changes:Array<Int>):Array<Int> {
		ensureLoaded();
		var changed:Map<Int, Bool> = [],
			found:Map<Int, Bool> = [],
			filtered:Array<Int> = [],
			queue:Array<Int> = [];
		for (key in changes) {
			changed.set(QueryRead.of(index, key), true);
			if (readsResult(key))
				queue.push(key);
			else
				filtered.push(QueryRead.of(index, key));
		}
		function reached(key:Int):Void {
			if (found.exists(key))
				return;
			var held = result(key);
			if (held == null || !readsAny(held, changed))
				return;
			found.set(key, true);
			var read = QueryRead.of(index, key);
			if (!changed.exists(read)) {
				changed.set(read, true);
				queue.push(key);
			}
		}
		if (filtered.length > 0) {
			if (readers.full)
				readers.rebuild(keyLimit(), visit -> forEachResult((key, held) -> {
					var group = readerGroup(held);
					if (group >= 0)
						visit(group, key, held);
				}));
			for (group in 0...readers.groups) {
				var hit = false;
				for (read in filtered)
					if (readers.mayRead(group, read)) {
						hit = true;
						break;
					}
				if (hit)
					for (key in readers.membersOf(group))
						reached(key);
			}
		}
		var next = 0;
		while (next < queue.length) {
			var list = resultReaders.get(queue[next++]);
			if (list != null)
				for (key in list)
					reached(key);
		}
		var keys = [for (key in found.keys()) key];
		keys.sort((left, right) -> left - right);
		return keys;
	}

	/**
	 * Pre-builds the read Bloom filters when they have outgrown their last build (`ReadFilter.full`), so the next warm edit
	 * does not pay for the rebuild on its critical path.
	 */
	public function sealFilters():Void {
		if (pendingDatabase != null || !readers.full)
			return;
		readers.rebuild(keyLimit(), visit -> forEachResult((key, held) -> {
			var group = readerGroup(held);
			if (group >= 0)
				visit(group, key, held);
		}));
	}

	static function readsAny(held:RecordedResult, keys:Map<Int, Bool>):Bool {
		for (i in 0...held.readCount)
			if (keys.exists(held.readAt(i)))
				return true;
		return false;
	}

	override public function memoryUsage():compiler.query.QueryMemoryClass.QueryKindMemory {
		var live = 0;
		for (held in results)
			if (held != null)
				live++;
		var history = (undoCommits.length + undoKeys.length) * 4 + undoResults.length * 8;
		var bytes = results.length * 8 + writtenAt.bytes() + (groupVersions.length + readPool.totalEntries()) * 4
			+ live * 32;
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: results.length,
			liveEntries: live,
			estimatedBytes: bytes,
			historyBytes: history,
			scratchBytes: recordedScratchBytes() + (effective.length + effectiveIn.length) * 4
				+ (effectiveSparse == null ? 0 : effectiveSparseCount * 16 + 64)
		};
	}

	/** Moves the walk stacks (`order`, `lowest`, `latest`) to `ColdArena` at idle; writes on warm edits happen in place. */
	override function releaseScratch():Void {
		super.releaseScratch();
		writtenAt.narrow();
		readPool.keepCold();
		readers.keepCold();
		order.keepCold();
		lowest.keepCold();
		latest.keepCold();
		if (effective.length > 0) {
			effective = [];
			effectiveIn = [];
		}
		effectiveSparse = null;
		effectiveSparseRevision = 0;
		effectiveSparseCount = 0;
	}

	/** The revision at which `key` last changed itself. */
	function ownChange(key:Int):Int
		throw new compiler.core.InternalError("query kind " + kindName + " has no ownChange");

	/** Pushes `key`'s reads (`QueryRead`) into `into`; returns whether any reads exist (true when `key` has a result/dependencies). */
	function pushReadsOf(key:Int, into:Array<Int>):Bool {
		var held = result(key);
		if (held == null)
			return false;
		for (i in 0...held.readCount)
			into.push(held.readAt(i));
		return true;
	}

	override public function changedAt(database:QueryDatabase, key:Int):Int
		return latestChange(key);

	/** Whether nothing `reads` names changed after `since`. */
	public function currentSince(reads:Array<Int>, since:Int):Bool {
		for (read in reads)
			if (readChange(read) > since)
				return false;
		return true;
	}

	/** Whether nothing `record` read changed after `since`. */
	public function currentResultSince(record:RecordedResult, since:Int):Bool {
		for (i in 0...record.readCount)
			if (readChange(record.readAt(i)) > since)
				return false;
		return true;
	}

	/** The latest change of read `read`: of this kind through `latestChange`, of another as that kind gives it. */
	public inline function readChange(read:Int):Int {
		var kind = QueryRead.kind(read);
		return kind == index ? latestChange(QueryRead.key(read)) : database.kindAt(kind)
			.changedAt(database, QueryRead.key(read));
	}

	/** The latest revision at which `key`, or anything it reads, changed. Memoized for the revision. */
	public function latestChange(key:Int):Int {
		ensureLoaded();
		var revision = database.revision;
		var memoized = lookupEffective(key, revision);
		if (memoized >= 0)
			return memoized;
		var startReads = walkReads.length;
		if (!pushReadsOf(key, walkReads)) {
			var change = ownChange(key);
			remember(key, change, revision);
			return change;
		}
		enterPrepared(key, startReads);
		while (path.length > 0) {
			var top = path.length - 1, node = path[top], position = positions[top];
			if (position < ends[top] && latest[node] < revision) {
				positions[top] = position + 1;
				var read = walkReads[position];
				if (QueryRead.kind(read) != index) {
					var change = database.kindAt(QueryRead.kind(read)).changedAt(database, QueryRead.key(read));
					if (change > latest[node])
						latest[node] = change;
					continue;
				}
				var successor = QueryRead.key(read);
				var succChange = lookupEffective(successor, revision);
				if (succChange >= 0) {
					if (succChange > latest[node])
						latest[node] = succChange;
				} else if (successor >= order.length || order[successor] == 0) {
					var nextStart = walkReads.length;
					pushReadsOf(successor, walkReads);
					enterPrepared(successor, nextStart);
				} else if (order[successor] < lowest[node])
					lowest[node] = order[successor];
				continue;
			}
			path.pop();
			positions.pop();
			ends.pop();
			// What a node reads follows what its parent reads: popped, it leaves the parent's at the end.
			walkReads.resize(top > 0 ? ends[top - 1] : 0);
			if (lowest[node] == order[node]) {
				// `node` heads a component: every member gets the latest change of all of them.
				var start = order[node] - 1, change = 0;
				for (index in start...members.length)
					if (latest[members[index]] > change)
						change = latest[members[index]];
				for (index in start...members.length) {
					var member = members[index];
					order[member] = 0;
					remember(member, change, revision);
				}
				members.resize(start);
			}
			if (path.length > 0) {
				var parent = path[path.length - 1];
				if (lowest[node] < lowest[parent])
					lowest[parent] = lowest[node];
				var knownNode = lookupEffective(node, revision);
				var change = knownNode >= 0 ? knownNode : latest[node];
				if (change > latest[parent])
					latest[parent] = change;
			}
		}
		var result = lookupEffective(key, revision);
		return result >= 0 ? result : 0;
	}

	inline function lookupEffective(key:Int, revision:Int):Int
		return if (effectiveIn.length > 0) {
			key < effectiveIn.length && effectiveIn[key] == revision ? effective[key] : -1;
		} else if (effectiveSparseRevision == revision && effectiveSparse != null) {
			var known = effectiveSparse.get(key);
			known != null ? known : -1;
		} else {
			-1;
		};

	function remember(key:Int, change:Int, revision:Int):Void {
		if (effectiveIn.length > 0) {
			if (key >= effectiveIn.length) {
				var nextLen = key + 1 + (key >> 2);
				QueryRead.extend(effectiveIn, nextLen);
				QueryRead.extend(effective, nextLen);
			}
			effective[key] = change;
			effectiveIn[key] = revision;
			return;
		}
		var sparse = effectiveSparse;
		if (sparse == null || effectiveSparseRevision != revision) {
			sparse = new Map<Int, Int>();
			effectiveSparse = sparse;
			effectiveSparseRevision = revision;
			effectiveSparseCount = 0;
		}
		if (!sparse.exists(key)) {
			effectiveSparseCount++;
			if (effectiveSparseCount > 4096 && effectiveSparseCount * 16 > key) {
				var maxKey = key;
				for (existing in sparse.keys())
					if (existing > maxKey)
						maxKey = existing;
				var nextLen = maxKey + 1 + (maxKey >> 2);
				QueryRead.extend(effectiveIn, nextLen);
				QueryRead.extend(effective, nextLen);
				for (existing => seen in sparse) {
					effective[existing] = seen;
					effectiveIn[existing] = revision;
				}
				effective[key] = change;
				effectiveIn[key] = revision;
				effectiveSparse = null;
				effectiveSparseRevision = 0;
				effectiveSparseCount = 0;
				return;
			}
		}
		sparse.set(key, change);
	}

	/** Puts `node` on the walk's path, with its reads already pushed onto `walkReads` starting at `readsStart`. */
	function enterPrepared(node:Int, readsStart:Int):Void {
		growWalk(node);
		members.push(node);
		order[node] = members.length;
		lowest[node] = members.length;
		latest[node] = ownChange(node);
		path.push(node);
		positions.push(readsStart);
		ends.push(walkReads.length);
	}

	/** Forgets every key's result and walk state, for a subclass that forgets its keys. */
	function clearKeys():Void {
		clearRecorded();
		readers.clear();
		readPool.clear();
		groupVersions.truncate(0);
		resultReaders.clear();
		results = [];
		writtenAt = new NarrowColumn();
		undoCommits = [];
		undoKeys = [];
		undoResults = [];
		effective = [];
		effectiveIn = [];
		effectiveSparse = null;
		effectiveSparseRevision = 0;
		effectiveSparseCount = 0;
		members = [];
		path = [];
		positions = [];
		ends = [];
		walkReads = [];
		order = new IntColumn();
		lowest = new IntColumn();
		latest = new IntColumn();
	}

	// The walk's stacks, kept between walks so that a walk allocates nothing once they have grown. What each node on the path reads
	// is copied into `walkReads`, after its parent's, and walked from `positions` to `ends`: an element of an array of arrays is
	// checked on each read, and the walk reads one per step.
	var members:Array<Int> = [];
	var path:Array<Int> = [];
	var positions:Array<Int> = [];
	var ends:Array<Int> = [];
	var walkReads:Array<Int> = [];

	// A positive order is the one-based position in members. A finished component frees a suffix,
	// so positions still order all active nodes. Completed keys are memoized in effectiveIn.
	var order = new IntColumn();
	var lowest = new IntColumn();
	var latest = new IntColumn();

	function growWalk(key:Int):Void
		if (order.length <= key) {
			var next = key + 1;
			order.resize(next);
			lowest.resize(next);
			latest.resize(next);
		}
}

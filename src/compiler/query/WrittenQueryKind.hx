package compiler.query;

import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * A kind whose values a build writes as what it made, for the next build to start from, and that no memo reads: what the inliner
 * published (`compiler.ir.passes.IrInliner.IrInlineQueries.runs`), which the next build compares its forms with, and what the session
 * scope keeps for the next build as a whole (`compiler.compilation.SessionScope`: the pipeline snapshot, the type uses, the
 * reachability, the HashLink function indices, the assembly snapshot, the program units, ...). A value is written
 * by key in the transaction of the build in progress (`write`), as a recorded kind's results are (`RecordedQueryKind`): the database
 * keeps it when the build is taken (`QueryDatabase.commit`) and undoes it when the session returns to a state before it
 * (`QueryDatabase.rollBack`). So a failed or rejected build leaves the values the state it started from had, without a copy of them
 * per state.
 *
 * A value a build changes in place rather than replaces (`changeInPlace`), such as a stage's run state or the program purity, is
 * not the one the state before it had any more: what undoes that build leaves no value, and the next build makes one anew.
 *
 * The IR stages' warm caches name memos of computed kinds (their slots, the functions they made), and say what those hold. A rollback
 * leaves the memos a build not taken made, unless it undoes a recorded result, when it drops those computed after the commit it
 * returns to (`QueryDatabase.rollBack`). Their kinds are made `namesMemos`: what undoes a write leaves no value, as the value before
 * may no longer say what the memos hold, and a rollback that drops memos empties the kind, values and what undoes them, so a cache
 * never outlives a memo it names. A build not taken so leaves the last taken build's value where it wrote none, and none where it
 * did.
 *
 * No memo reads these values, so undoing one leaves every memo holding (`undoAfter`). Most are not persisted: a new process starts
 * without them. A kind persisted by its owner (`persistAs`), such as the prints of the modules' declarations
 * (`compiler.semantic.DeclarationPrints.ModulePrintTables`), keeps by key the revision its value was last written, removed or undone
 * at, and a store's segment holds the values set or removed after the segment before it, as a recorded kind's results are kept
 * (`RecordedQueryKind.storedSince`); a load restores them outside any build's transaction.
 *
 * Stores values as a shared erased column so every query kind uses one class rather than specializing per value type.
 */
class WrittenQueryKind<V> extends QueryKindBase {
	/** By key, its value as written so far, committed or not; null for none. */
	var values:Array<Null<V>> = [];

	// What undoes each write, oldest first: the commit that took it (`open` while none has), its key and the value it replaced.
	var undoCommits:Array<Int> = [];
	var undoKeys:Array<Int> = [];
	var undoValues:Array<Null<V>> = [];

	/** The commit of a write no commit took yet (`commitWrites`). */
	final open = 0x7FFFFFFF;

	/**
	 * Whether the values name memos of computed kinds: what undoes a write leaves none, and a rollback that drops memos empties the
	 * kind (`forgetComputedAfter`).
	 */
	final namesMemos:Bool;

	/**
	 * Whether superseded values saved in `undoValues` are cleared once their write commits (`commitWrites`): uncommitted rollbacks
	 * (failed builds, validations) still restore the last committed value, while live sessions with retractable history never keep
	 * multiple generations of large recomputable caches (`IrInlineRun`, `HlLinkedIndices`, `AssemblySnapshot`).
	 */
	final discardCommittedUndo:Bool;

	public function new(name:String, namesMemos = false, discardCommittedUndo = false) {
		super(name);
		this.namesMemos = namesMemos;
		this.discardCommittedUndo = discardCommittedUndo;
	}

	/** The database whose revisions date what a store's next segment holds (`writtenAt`); null for a kind that is not persisted. */
	var database:Null<QueryDatabase> = null;

	var writeValue:Null<(V, QueryStoreWriter) -> Void> = null;
	var readValue:Null<(QueryStoreReader, QueryStoreLoad) -> Null<V>> = null;

	/**
	 * By key, the revision its value was last written, removed or undone at, 0 for none since the kind was made or loaded: what a
	 * store's next segment writes. A load restores what the store holds, so it writes nothing here.
	 */
	var writtenAt = new NarrowColumn();

	/**
	 * Writes the kind to a store, its keys named by `identity` and its values written by `write` and read back by `read`, given the
	 * load to find the keys of other kinds a value names (`QueryStoreLoad.read`); a value `read` cannot give (null) is none. The
	 * kind loads when first used. A kind whose values name memos is never persisted: a new process has none of them.
	 */
	public function persistAs(database:QueryDatabase, identity:QueryKeyIdentity,
			@:escaping write:(V, QueryStoreWriter) -> Void,
			@:escaping read:(QueryStoreReader, QueryStoreLoad) -> Null<V>):WrittenQueryKind<V> {
		if (namesMemos)
			throw new compiler.core.InternalError("written kind " + kindName + " names memos and is not persisted");
		this.database = database;
		keyIdentity = identity;
		writeValue = write;
		readValue = read;
		return this;
	}

	/** `key`'s value, or null for none. */
	public inline function value(key:Int):Null<V> {
		ensureLoaded();
		return key < values.length ? values[key] : null;
	}

	/** Gives `visit` every value the kind holds, for work between builds that leaves each the same to its readers. */
	public function eachValue(visit:(V) -> Void):Void
		for (value in values)
			if (value != null)
				visit(value);

	/** Sets `key`'s value, or removes it (null), in the transaction of the build in progress. */
	public function write(key:Int, value:Null<V>):Void {
		ensureLoaded();
		while (values.length <= key)
			values.push(null);
		var before = values[key];
		if (before == value)
			return;
		undoCommits.push(open);
		undoKeys.push(key);
		undoValues.push(namesMemos ? null : before);
		values[key] = value;
		written(key);
	}

	/** Dates `key`'s value at the revision under way, for a persisted kind: a store's next segment holds it. */
	function written(key:Int):Void {
		var db = database;
		if (db == null)
			return;
		while (writtenAt.length <= key)
			writtenAt.push(0);
		writtenAt[key] = db.revision;
	}

	/**
	 * Says that the build in progress changes `key`'s value in place: the value the transaction started with is gone, so what undoes
	 * the transaction leaves none at `key`. Nothing when the transaction wrote or changed `key` already, as what undoes that stands.
	 */
	public function changeInPlace(key:Int):Void {
		var index = undoCommits.length;
		while (index > 0 && undoCommits[index - 1] == open) {
			index--;
			if (undoKeys[index] == key)
				return;
		}
		if (value(key) == null)
			return;
		undoCommits.push(open);
		undoKeys.push(key);
		undoValues.push(null);
	}

	override public function dropValues():Void
		clear();

	/** Drops every value and what undoes them, for a compile that keeps no session: the values would stay alive. */
	public function clear():Void {
		cancelPendingLoad();
		writtenAt = new NarrowColumn();
		values = [];
		undoCommits = [];
		undoKeys = [];
		undoValues = [];
	}

	override function commitWrites(commit:Int):Void {
		var index = undoCommits.length - 1;
		while (index >= 0 && undoCommits[index] == open) {
			undoCommits[index] = commit;
			if (discardCommittedUndo)
				undoValues[index] = null;
			index--;
		}
	}

	/** Undoes the writes after `commit`; no memo read a written value, so none is dropped for it (`undoesResultsAfter`). */
	override function undoAfter(commit:Int):Void {
		var index = undoCommits.length;
		while (index > 0 && undoCommits[index - 1] > commit) {
			index--;
			values[undoKeys[index]] = undoValues[index];
			// A store's next segment may hold the value undone.
			written(undoKeys[index]);
		}
		if (index < undoCommits.length) {
			undoCommits.resize(index);
			undoKeys.resize(index);
			undoValues.resize(index);
		}
	}

	override function holdsMemoNames():Bool
		return namesMemos;

	override function forgetComputedAfter(since:Int):Bool {
		if (namesMemos)
			clear();
		return false;
	}

	override function forgetUndo(through:Int):Void {
		var count = 0;
		while (count < undoCommits.length && undoCommits[count] <= through)
			count++;
		if (count == 0)
			return;
		// A plain session forgets every undo at each commit: emptied in place, without the arrays a splice returns.
		if (count == undoCommits.length) {
			undoCommits.truncate(0);
			undoKeys.truncate(0);
			undoValues.truncate(0);
			return;
		}
		undoCommits.splice(0, count);
		undoKeys.splice(0, count);
		undoValues.splice(0, count);
	}

	override function supportsLazyLoad():Bool
		return true;

	override function changedSince(since:Int):Bool {
		if (pendingDatabase != null)
			return false;
		for (at in writtenAt)
			if (at > since)
				return true;
		return false;
	}

	/**
	 * Writes the values set or removed after revision `since`, a removed one as none, or every value for a whole store (`since` 0):
	 * by key, whether it has a value, then the value.
	 */
	override function save(output:QueryStoreWriter, since:Int):Void
		writeValues(output, since, null, writeValue);

	/** Write a subset of the live values using the target section’s value codec when supplied. */
	public function writeSnapshot(output:QueryStoreWriter, @:escaping include:(Int) -> Bool,
			?encode:(V, QueryStoreWriter) -> Void):Void {
		ensureLoaded();
		writeValues(output, 0, include, encode ?? writeValue);
	}

	function writeValues(output:QueryStoreWriter, since:Int, include:Null<(Int) -> Bool>,
			write:Null<(V, QueryStoreWriter) -> Void>):Void {
		var identity = keyIdentity;
		if (identity == null || write == null)
			return;
		var keys = since == 0
			? [for (key in 0...values.length) if (values[key] != null && (include == null || include(key))) key] : [
				for (key in 0...writtenAt.length) if (writtenAt[key] > since) key
			];
		output.count(keys.length);
		for (key in keys) {
			identity.write(key, output);
			var held = key < values.length ? values[key] : null;
			output.flag(held != null);
			if (held != null)
				write(held, output);
		}
	}

	/** No other kind reads this one's keys: the segment's values are read where its section starts (`loadMemos`). */
	override function loadKeys(input:QueryStoreReader):Void
		loadedMemosAt = input.tell();

	/** Takes the values a segment holds, a later segment's in place of an earlier one's, outside any build's transaction. */
	override function loadMemos(input:QueryStoreReader,
			load:QueryStoreLoad):Void {
		var identity = keyIdentity, read = readValue;
		if (identity == null || read == null)
			throw new compiler.core.InternalError("written kind " + kindName + " is not persisted");
		input.seek(loadedMemosAt);
		for (_ in 0...input.count()) {
			var key = identity.read(input), loaded = input.flag() ? read(input, load) : null;
			if (key < 0)
				continue;
			while (values.length <= key)
				values.push(null);
			values[key] = loaded;
		}
	}

	override public function memoryUsage():compiler.query.QueryMemoryClass.QueryKindMemory {
		var live = 0;
		for (v in values)
			if (v != null)
				live++;
		var history = (undoCommits.length + undoKeys.length) * 4 + undoValues.length * 8;
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: values.length,
			liveEntries: live,
			estimatedBytes: values.length * 8 + writtenAt.bytes(),
			historyBytes: history,
			scratchBytes: recordedScratchBytes()
		};
	}
}

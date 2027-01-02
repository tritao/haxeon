package compiler.ir.reuse;

import compiler.ir.IrFunction;
import compiler.query.NarrowColumn;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;

/**
 * What a whole-program step over the final IR works out from one function alone (its signature text, the natives its rows call, the
 * field stores it makes), as a kind of the session's database keyed by the number of the function's name: a value holds while it
 * was made from the same function object (`IrFunction.version`, never given twice), which is never changed once made. Nothing reads
 * a value through the database, so a value has no revisions of its own: the columns are the value, the version it was made from and
 * the last revision a build asked for it, by which the database sweeps the values no build asked for (docs/design/QUERY_ENGINE.md,
 * Whole-program steps). A rollback leaves them: a value is right for its function object whichever build made it.
 *
 * A kind persisted (`persistAs`, ADR 0025 decision 9) writes each value with its function's key and the version it was made from
 * through the function table, which maps that version to the function the store holds: a restarted process takes the value while
 * the function it asks about is that loaded one, so a stored contribution is not made again from the function's body.
 *
 * Shares one erased class across value types to avoid duplicating the query machinery per reference type.
 */
class IrFunctionValues<V> extends QueryKindBase {
	final database:QueryDatabase;

	/** Whether two values of one function read the same to the step (`--check-reuse`). */
	public final same:(V, V) -> Bool;

	/**
	 * The values as entries, chained by key from `heads`: a function changed by a stage has a value for each version a step asked
	 * about (a walk over the input and one over a later stage's output read different objects of one name). By entry: the value,
	 * the version of the function it was made from (0 for a free entry), the last revision it was asked for, the revision it was
	 * kept at (0 for one a store gave: a segment after the first writes only those kept since), its key and the next entry of the
	 * key (each entry plus one, 0 for none, as in `heads`).
	 */
	var values:Array<Null<V>> = [];

	var from = new NarrowColumn();
	var askedIn = new NarrowColumn();
	var keptAt = new NarrowColumn();
	var keys = new NarrowColumn();
	var next = new NarrowColumn();

	/**
	 * For values loaded lazily from a query store: byte offset + 1 (0 for not lazy), shared per-segment sources, and (only when
	 * more than one segment loaded into this kind) per-entry source indices.
	 */
	var lazyOffsets = new NarrowColumn();

	var lazySources:Array<{
		reader:compiler.query.QueryStore.QueryStoreReader,
		segment:compiler.ir.codec.IrFunctionTable.IrFunctionSegment
	}> = [];

	var lazySourceIds:Array<Int> = [];

	/** By key, its first entry plus one, 0 for none. */
	var heads = new NarrowColumn();

	/**
	 * The entry freed last (+ 1, 0 for none), which the next value kept takes: `next` of a free entry is the one freed before it.
	 */
	var freed = 0;

	/** The last revision a value was asked for or kept: a sweep leaves a kind the build did not use alone. */
	var usedAt = 0;

	/** Whether an entry was taken since the last sweep: a kind that took none holds no more values than the sweep left. */
	var grown = false;

	/**
	 * When true, `sweep` retains the most recent entry (`heads[key]`) for each key and only frees older superseded versions:
	 * for per-unit caches (such as `UnitIrFacts`) that an incremental edit only queries for changed modules.
	 */
	var keepLatestOnSweep = false;

	/** Marks this kind to keep each key's latest version across sweeps while still reclaiming superseded versions. */
	public function keepingLatest():IrFunctionValues<V> {
		keepLatestOnSweep = true;
		return this;
	}

	/** How values are written to a store, and the table their functions are numbered in; null for a kind not persisted. */
	var codec:Null<compiler.query.QueryStore.QueryValueCodec<V>> = null;

	var table:Null<compiler.ir.codec.IrFunctionTable> = null;

	public function new(database:QueryDatabase, name:String, @:escaping same:(V, V) -> Bool,
			?memoryClass:compiler.query.QueryMemoryClass) {
		super(name);
		this.database = database;
		this.same = same;
		database.register(this, memoryClass ?? compiler.query.QueryMemoryClass.Decides);
	}

	override public function memoryUsage():compiler.query.QueryMemoryClass.QueryKindMemory {
		var live = 0;
		for (v in from)
			if (v != 0)
				live++;
		var bytes = from.bytes() + askedIn.bytes() + keptAt.bytes() + keys.bytes() + next.bytes() + heads.bytes()
			+ lazyOffsets.bytes() + lazySourceIds.length * 4 + values.length * 8;
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: values.length,
			liveEntries: live,
			estimatedBytes: bytes,
			historyBytes: 0,
			scratchBytes: recordedScratchBytes()
		};
	}

	/** Writes the kind's values to a store with `codec`, their functions numbered in `table`. */
	public function persistAs(table:compiler.ir.codec.IrFunctionTable,
			codec:compiler.query.QueryStore.QueryValueCodec<V>):IrFunctionValues<V> {
		keyIdentity = IrStageMemos.functionKeyIdentity;
		this.table = table;
		this.codec = codec;
		return this;
	}

	override function supportsLazyLoad():Bool
		return true;

	override function requiredTable():Null<compiler.query.QueryStore.QueryObjectTable>
		return table;

	/** The value made from `fn`; null when there is none, and the caller makes it (`keep`). */
	public function of(fn:IrFunction):Null<V> {
		ensureLoaded();
		var entry = entryOf(fn.symbol.functionKey(), fn.version);
		if (entry < 0)
			return null;
		var revision = database.revision;
		askedIn[entry] = revision;
		usedAt = revision;
		var value = values[entry];
		if (value == null && lazyOffsets[entry] != 0)
			return decodeEntry(entry);
		return value;
	}

	/** Decodes a lazily loaded entry from its mapped segment on first read and caches it in `values`. */
	function decodeEntry(entry:Int):V {
		var atPlus = lazyOffsets[entry],
			codec = this.codec,
			table = this.table;
		if (atPlus == 0 || codec == null || table == null)
			throw new compiler.core.InternalError('lazy value of $kindName has no reader');
		var srcIdx = entry < lazySourceIds.length ? lazySourceIds[entry] : 0;
		var source = lazySources[srcIdx];
		var reader = source.reader, at = atPlus - 1, segment = source.segment;
		lazyOffsets[entry] = 0;
		var saved = reader.tell();
		reader.seek(at);
		var value = try {
			table.withSegment(segment, () -> codec.read(reader, keys[entry]));
		} catch (error:Exception) {
			reader.seek(saved);
			throw error;
		};
		reader.seek(saved);
		values[entry] = value;
		return value;
	}

	/** The entry of `key` made from `version`, or -1. */
	function entryOf(key:Int, version:Int):Int {
		var link = key < heads.length ? heads[key] : 0;
		while (link != 0) {
			var entry = link - 1;
			if (from[entry] == version)
				return entry;
			link = next[entry];
		}
		return -1;
	}

	/**
	 * The value made from `fn`: the one kept, else made by `make` from `fn` alone and kept. With `--check-reuse` a kept value is made
	 * again and compared.
	 */
	public function made(fn:IrFunction, make:(IrFunction) -> V):V {
		var known = of(fn);
		if (known == null)
			return keep(fn, make(fn));
		if (database.checkReuse && !same(known, make(fn)))
			throw new compiler.core.InternalError('--check-reuse: $kindName kept a value of ${fn.name} that differs from its instructions');
		return known;
	}

	/**
	 * Whether a value for `fn` is held, in memory or in a store segment loaded lazily: it decodes none and counts as asking for
	 * none (`askedIn`, `usedAt`), leaving both to `of` (the contract at `IrStageMemos.readMisses`). The kind's keys and offsets
	 * are loaded first when they have not been.
	 */
	public function has(fn:IrFunction):Bool {
		if (fn.version == 0)
			return false;
		ensureLoaded();
		var entry = entryOf(fn.symbol.functionKey(), fn.version);
		return entry >= 0 && (values[entry] != null || lazyOffsets[entry] != 0);
	}

	/**
	 * Makes and keeps, on the IR threads (`IrStageMemos.readMisses`), the values of those of `functions` that have none, so that
	 * a loop asking `made` of each reads no body. `reader` gives a thread its `make`. `functions` is exactly what that loop visits
	 * (the contract at `IrStageMemos.readMisses`).
	 */
	public function readAhead(functions:Array<IrFunction>, memos:IrStageMemos,
			@:escaping reader:() -> ((IrFunction) -> V)):Void {
		if (memos.checks || functions.length < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS)
			return;
		var missed = [for (fn in functions) if (fn.version != 0 && !has(fn)) fn],
			made = memos.readMisses(missed, reader);
		if (made == null)
			return;
		for (index in 0...missed.length) {
			var value = made[index];
			if (value != null)
				keep(missed[index], value);
		}
	}

	/** Keeps `value`, made from `fn` alone, and returns it. */
	public function keep(fn:IrFunction, value:V):V {
		ensureLoaded();
		var revision = database.revision;
		keptAt[set(fn.symbol.functionKey(), fn.version, value, revision)] = revision;
		return value;
	}

	/** Sets the value of `key` made from `version`, in its entry or a new one, which it returns. */
	function set(key:Int, version:Int, value:Null<V>, revision:Int):Int {
		var entry = entryOf(key, version);
		if (entry < 0) {
			if (key >= heads.length) {
				// As long as the names numbered, with a little room: half again would leave a third of the column empty.
				var named = compiler.ir.IrSymbol.functionKeysGiven(), length = key + 1 > named ? key + 1 : named;
				heads.extend(length + (length >> 4));
			}
			if (freed != 0) {
				entry = freed - 1;
				freed = next[entry];
			} else {
				entry = from.length;
				values.push(null);
				from.push(0);
				askedIn.push(0);
				keptAt.push(0);
				keys.push(0);
				next.push(0);
				lazyOffsets.push(0);
				if (lazySourceIds.length > 0)
					lazySourceIds.push(0);
			}
			from[entry] = version;
			keys[entry] = key;
			next[entry] = heads[key];
			heads[key] = entry + 1;
			grown = true;
		}
		values[entry] = value;
		lazyOffsets[entry] = 0;
		askedIn[entry] = revision;
		usedAt = revision;
		return entry;
	}

	/** Records a lazily loaded entry pointing at `at` in `sourceIdx` without decoding its value yet. */
	function setLazy(key:Int, version:Int, at:Int, sourceIdx:Int, revision:Int):Int {
		var entry = set(key, version, null, revision);
		lazyOffsets[entry] = at + 1;
		if (sourceIdx > 0 || lazySourceIds.length > 0) {
			if (entry >= lazySourceIds.length)
				QueryRead.extend(lazySourceIds, from.length);
			lazySourceIds[entry] = sourceIdx;
		}
		return entry;
	}

	override function changedSince(since:Int):Bool {
		if (pendingDatabase != null || codec == null)
			return false;
		for (entry in 0...from.length)
			if (from[entry] != 0 && keptAt[entry] > since)
				return true;
		return false;
	}

	/** Writes the values kept after revision `since`, or every value for a whole store (`since` 0): a later segment's replace an earlier one's. */
	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {
		var codec = this.codec, table = this.table, identity = keyIdentity;
		if (codec == null || table == null || identity == null)
			return;
		var written = [
			for (entry in 0...from.length) if (from[entry] != 0 && (since == 0 || keptAt[entry] > since)) entry
		];
		output.int(written.length);
		for (entry in written) {
			// A kept entry holds its value or, loaded from a store and not read since, its offset there.
			var key = keys[entry], value = values[entry] ?? decodeEntry(entry);
			identity.write(key, output);
			table.version(from[entry], output);
			var section = output.beginSection();
			codec.write(value, key, output);
			output.endSection(section);
		}
	}

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void
		loadedMemosAt = input.tell();

	/** Records each entry's offset in the segment without decoding its value until `of` asks for it. */
	override function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {
		var codec = this.codec, table = this.table, identity = keyIdentity;
		if (codec == null || table == null || identity == null)
			throw new compiler.core.InternalError('query kind $kindName is not persisted');
		input.seek(loadedMemosAt);
		var count = input.int();
		if (count == 0)
			return;
		var revision = database.revision,
			sourceIdx = lazySources.length;
		lazySources.push({reader: input, segment: table.currentSegment()});
		var names = identity.names;
		var pages = names != null ? input.resolvePages(names) : null;
		if (from.length == 0 && freed == 0 && sourceIdx == 0) {
			var named = compiler.ir.IrSymbol.functionKeysGiven();
			if (named > heads.length)
				heads.extend(named + (named >> 4));
			values.resize(count);
			from.extend(count);
			askedIn.extend(count);
			keptAt.extend(count);
			keys.extend(count);
			next.extend(count);
			lazyOffsets.extend(count);
			var out = 0,
				heads = this.heads,
				from = this.from,
				askedIn = this.askedIn,
				keys = this.keys,
				next = this.next,
				lazyOffsets = this.lazyOffsets;
			for (_ in 0...count) {
				var key = names != null && pages != null ? input.namedWithPages(names, pages) : identity.read(input);
				var version = table.loadedVersion(input), at = input.skipSection();
				if (key >= 0 && version > 0) {
					if (key >= heads.length) {
						var curNamed = compiler.ir.IrSymbol.functionKeysGiven();
						var length = key + 1 > curNamed ? key + 1 : curNamed;
						heads.extend(length + (length >> 4));
					}
					from[out] = version;
					askedIn[out] = revision;
					keys[out] = key;
					next[out] = heads[key];
					heads[key] = out + 1;
					lazyOffsets[out] = at + 1;
					out++;
				}
			}
			if (out < count) {
				values.resize(out);
				from.resize(out);
				askedIn.resize(out);
				keptAt.resize(out);
				keys.resize(out);
				next.resize(out);
				lazyOffsets.resize(out);
			}
			if (out > 0) {
				grown = true;
				usedAt = revision;
			}
			return;
		}
		for (_ in 0...count) {
			var key = names != null && pages != null ? input.namedWithPages(names, pages) : identity.read(input),
				version = table.loadedVersion(input),
				at = input.skipSection();
			if (key >= 0 && version > 0)
				keptAt[setLazy(key, version, at, sourceIdx, revision)] = 0;
		}
	}

	override function releaseScratch():Void {
		super.releaseScratch();
		// The functions the next build makes have versions greater than all given.
		from.narrowTo(IrFunction.versionsGiven());
		askedIn.narrow();
		keptAt.narrow();
		keys.narrow();
		// An entry of a function changed links to the one before it, which most have not.
		next.narrowTo(from.length);
		lazyOffsets.narrow();
		heads.narrow();
	}

	/** Calls `visit` with every currently decoded value held in this table (does not decode lazy entries). */
	public function eachValue(visit:(V) -> Void):Void {
		for (value in values)
			if (value != null)
				visit(cast value);
	}

	/** Drops every value, for a session that ends: the values would stay alive. */
	public function clear():Void {
		cancelPendingLoad();
		values = [];
		from = new NarrowColumn();
		askedIn = new NarrowColumn();
		keptAt = new NarrowColumn();
		keys = new NarrowColumn();
		next = new NarrowColumn();
		lazyOffsets = new NarrowColumn();
		lazySources = [];
		lazySourceIds = [];
		heads = new NarrowColumn();
		freed = 0;
		grown = false;
	}

	/**
	 * Frees every entry of `key`, a function's whose module left the program: a kind that keeps each key's latest version
	 * (`keepingLatest`) would keep it for good. A value asked for again is made again.
	 */
	public function forget(key:Int):Void {
		if (pendingDatabase != null || key >= heads.length)
			return;
		var link = heads[key];
		heads[key] = 0;
		while (link != 0) {
			var entry = link - 1;
			link = next[entry];
			release(entry);
		}
	}

	/** Gives back `entry`, no longer in its key's chain. `keptAt` stays: it is read of an entry in use alone, and taking the entry again sets it. */
	function release(entry:Int):Void {
		from[entry] = 0;
		values[entry] = null;
		lazyOffsets[entry] = 0;
		next[entry] = freed;
		freed = entry + 1;
	}

	/** Takes `entry` out of its key's chain. */
	function unlink(entry:Int):Void {
		var key = keys[entry], link = heads[key];
		if (link == entry + 1) {
			heads[key] = next[entry];
			return;
		}
		while (link != 0) {
			var previous = link - 1;
			link = next[previous];
			if (link == entry + 1) {
				next[previous] = next[entry];
				return;
			}
		}
		throw new compiler.core.InternalError('an entry of $kindName is not in its key\'s chain');
	}

	/** Frees the entries no build asked for since `since`, unlinking each from its key's chain. */
	override public function sweep(since:Int):Int {
		if (pendingDatabase != null || usedAt < since || !grown)
			return 0;
		grown = false;
		return keepLatestOnSweep ? sweepSuperseded(since) : sweepUnasked(since);
	}

	/** `sweep` of a kind that keeps none unasked: they are found by entry, without walking each key's chain. */
	function sweepUnasked(since:Int):Int {
		var dropped = 0, entry = askedIn.nextUsedBelow(from, since, 0);
		while (entry >= 0) {
			unlink(entry);
			release(entry);
			dropped++;
			entry = askedIn.nextUsedBelow(from, since, entry + 1);
		}
		return dropped;
	}

	/**
	 * `sweep` of a kind that keeps each key's latest version, most of which no build of an edit asks for: only an entry another
	 * one links to can go, so the entries in use that link to one are what is looked through.
	 */
	function sweepSuperseded(since:Int):Int {
		var dropped = 0, entry = next.nextUsedSet(from, 0);
		while (entry >= 0) {
			var link = next[entry];
			while (link != 0 && askedIn[link - 1] < since) {
				var older = link - 1;
				link = next[older];
				next[entry] = link;
				release(older);
				dropped++;
			}
			entry = next.nextUsedSet(from, entry + 1);
		}
		return dropped;
	}
}

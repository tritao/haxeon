package compiler.ir.reuse;

import compiler.ir.model.IrFunction;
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
 * `@:generic`: one per value type, whose values are a typed column.
 */
@:generic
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

	var from:Array<Int> = [];
	var askedIn:Array<Int> = [];
	var keptAt:Array<Int> = [];
	var keys:Array<Int> = [];
	var next:Array<Int> = [];

	/** For values loaded lazily from a query store: the segment reader, byte offset, and table snapshot until first read. */
	var lazyReaders:Array<Null<compiler.query.QueryStore.QueryStoreReader>> = [];

	var lazyOffsets:Array<Int> = [];
	var lazySegments:Array<Null<{
		identities:Null<compiler.ir.codec.IrIdentities.IrIdentityReader>,
		loaded:Array<IrFunction>
	}>> = [];

	/** By key, its first entry plus one, 0 for none. */
	var heads:Array<Int> = [];

	/** Entries a sweep freed, for the next values kept. */
	var free:Array<Int> = [];

	/** The last revision a value was asked for or kept: a sweep leaves a kind the build did not use alone. */
	var usedAt = 0;

	/** Whether an entry was taken since the last sweep: a kind that took none holds no more values than the sweep left. */
	var grown = false;

	/** How values are written to a store, and the table their functions are numbered in; null for a kind not persisted. */
	var codec:Null<compiler.query.QueryStore.QueryValueCodec<V>> = null;

	var table:Null<compiler.ir.codec.IrFunctionTable> = null;

	public function new(database:QueryDatabase, name:String, @:escaping same:(V, V) -> Bool) {
		super(name);
		this.database = database;
		this.same = same;
		database.register(this);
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
		if (value == null && lazyReaders[entry] != null)
			return decodeEntry(entry);
		return value;
	}

	/** Decodes a lazily loaded entry from its mapped segment on first read and caches it in `values`. */
	function decodeEntry(entry:Int):V {
		var reader = lazyReaders[entry],
			at = lazyOffsets[entry],
			segment = lazySegments[entry],
			codec = this.codec,
			table = this.table;
		if (reader == null || codec == null || table == null)
			throw new compiler.core.InternalError('lazy value of $kindName has no reader');
		lazyReaders[entry] = null;
		lazyOffsets[entry] = 0;
		lazySegments[entry] = null;
		var saved = reader.tell();
		reader.seek(at);
		var value = try {
			table.withSegment(segment, () -> codec.read(reader, keys[entry]));
		} catch (error:haxe.Exception) {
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
	public function made(fn:IrFunction, make:IrFunction->V):V {
		var known = of(fn);
		if (known == null)
			return keep(fn, make(fn));
		if (database.checkReuse && !same(known, make(fn)))
			throw new compiler.core
				.InternalError('--check-reuse: $kindName kept a value of ${fn.name} that differs from its instructions');
		return known;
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
				var named = compiler.ir.model.IrSymbol.functionKeysGiven(), length = key + 1 > named ? key + 1 : named;
				QueryRead.extend(heads, length + (length >> 4));
			}
			var freed = free.pop();
			if (freed != null)
				entry = freed;
			else {
				entry = from.length;
				values.push(null);
				from.push(0);
				askedIn.push(0);
				keptAt.push(0);
				keys.push(0);
				next.push(0);
				lazyReaders.push(null);
				lazyOffsets.push(0);
				lazySegments.push(null);
			}
			from[entry] = version;
			keys[entry] = key;
			next[entry] = heads[key];
			heads[key] = entry + 1;
			grown = true;
		}
		values[entry] = value;
		lazyReaders[entry] = null;
		lazyOffsets[entry] = 0;
		lazySegments[entry] = null;
		askedIn[entry] = revision;
		usedAt = revision;
		return entry;
	}

	/** Records a lazily loaded entry pointing at `at` in `reader` without decoding its value yet. */
	function setLazy(key:Int, version:Int, reader:compiler.query.QueryStore.QueryStoreReader, at:Int,
			segment:Null<{
				identities:Null<compiler.ir.codec.IrIdentities.IrIdentityReader>,
				loaded:Array<IrFunction>
			}>,
			revision:Int):Int {
		var entry = set(key, version, null, revision);
		lazyReaders[entry] = reader;
		lazyOffsets[entry] = at;
		lazySegments[entry] = segment;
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
			var key = keys[entry], value = values[entry];
			if (value == null && lazyReaders[entry] != null)
				value = decodeEntry(entry);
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
		var revision = database.revision, segment = table.currentSegment();
		for (_ in 0...input.int()) {
			var key = identity.read(input), version = table.loadedVersion(input), at = input.skipSection();
			if (key >= 0 && version > 0)
				keptAt[setLazy(key, version, input, at, segment, revision)] = 0;
		}
	}

	/** Frees the entries no build asked for since `since`, unlinking each from its key's chain. */
	override public function sweep(since:Int):Int {
		if (pendingDatabase != null || usedAt < since || !grown)
			return 0;
		grown = false;
		var dropped = 0;
		for (key in 0...heads.length) {
			var link = heads[key], previous = -1;
			while (link != 0) {
				var entry = link - 1;
				link = next[entry];
				if (askedIn[entry] < since) {
					if (previous < 0)
						heads[key] = link;
					else
						next[previous] = link;
					from[entry] = 0;
					keptAt[entry] = 0;
					values[entry] = null;
					lazyReaders[entry] = null;
					lazyOffsets[entry] = 0;
					lazySegments[entry] = null;
					next[entry] = 0;
					free.push(entry);
					dropped++;
				} else
					previous = entry;
			}
		}
		return dropped;
	}
}

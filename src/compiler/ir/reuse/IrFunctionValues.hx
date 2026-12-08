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

	/** By key: the value, the version of the function it was made from (0 for none), and the last revision it was asked for. */
	var values:Array<Null<V>> = [];

	var from:Array<Int> = [];
	var askedIn:Array<Int> = [];

	/** The last revision a value was asked for or kept: a sweep leaves a kind the build did not use alone. */
	var usedAt = 0;

	/** Whether a key gained a value since the last sweep: a kind that gained none holds no more values than the sweep left. */
	var grown = false;

	/** By key, the revision its value was kept at, 0 for one a store gave: a segment after the first writes only those kept since. */
	var keptAt:Array<Int> = [];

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

	/** The value made from `fn`; null when there is none, and the caller makes it (`keep`). */
	public function of(fn:IrFunction):Null<V> {
		var key = fn.symbol.functionKey();
		if (key >= from.length || from[key] != fn.version)
			return null;
		var revision = database.revision;
		askedIn[key] = revision;
		usedAt = revision;
		return values[key];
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
		var key = fn.symbol.functionKey(), revision = database.revision;
		set(key, fn.version, value, revision);
		keptAt[key] = revision;
		return value;
	}

	function set(key:Int, version:Int, value:V, revision:Int):Void {
		if (key >= from.length) {
			// As long as the names numbered, with a little room: half again would leave a third of each column empty.
			var named = compiler.ir.model.IrSymbol.functionKeysGiven(), length = key + 1 > named ? key + 1 : named;
			length += length >> 4;
			values.resize(length);
			QueryRead.extend(from, length);
			QueryRead.extend(askedIn, length);
			QueryRead.extend(keptAt, length);
		}
		if (from[key] == 0)
			grown = true;
		values[key] = value;
		from[key] = version;
		askedIn[key] = revision;
		usedAt = revision;
	}

	override function changedSince(since:Int):Bool {
		if (codec == null)
			return false;
		for (key in 0...from.length)
			if (from[key] != 0 && keptAt[key] > since)
				return true;
		return false;
	}

	/** Writes the values kept after revision `since`, or every value for a whole store (`since` 0): a later segment's replace an earlier one's. */
	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {
		var codec = this.codec, table = this.table, identity = keyIdentity;
		if (codec == null || table == null || identity == null)
			return;
		var written = [for (key in 0...from.length) if (from[key] != 0 && (since == 0 || keptAt[key] > since)) key];
		output.int(written.length);
		for (key in written) {
			identity.write(key, output);
			table.version(from[key], output);
			codec.write(values[key], key, output);
		}
	}

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void
		loadedMemosAt = input.tell();

	/** Takes the segment's values whose functions the store holds; a value for a key or function this process lacks is skipped. */
	override function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {
		var codec = this.codec, table = this.table, identity = keyIdentity;
		if (codec == null || table == null || identity == null)
			throw new compiler.core.InternalError('query kind $kindName is not persisted');
		input.seek(loadedMemosAt);
		var revision = database.revision;
		for (_ in 0...input.int()) {
			var key = identity.read(input), version = table.loadedVersion(input), value = codec.read(input, key);
			if (key >= 0 && version > 0) {
				set(key, version, value, revision);
				keptAt[key] = 0;
			}
		}
	}

	override public function sweep(since:Int):Int {
		if (usedAt < since || !grown)
			return 0;
		grown = false;
		var dropped = 0;
		for (key in 0...from.length)
			if (from[key] != 0 && askedIn[key] < since) {
				from[key] = 0;
				keptAt[key] = 0;
				values[key] = null;
				dropped++;
			}
		return dropped;
	}
}

package compiler.ir.reuse;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrTypeIds;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;

/**
 * A whole-program walk or step at one place in the pipeline as a kind of the session's database (docs/design/QUERY_ENGINE.md,
 * Whole-program steps): what it reads, settled once per build (`settle`), and the memo of its result, whose reads are keys of the
 * kind. Key 0 is what its caller gave it, the program's tables (`IrWalkTables`) and the names, order, retention and provider rows
 * of the functions it may read; for the function whose name's number is `k`, key `2k + 1` is its summary `S` (its edges,
 * `IrWalkSummary`, or what a step reads of it), read where the walk follows it (`summary`) and made the first time a walk does,
 * and key `2k + 2` its signature, read where the walk reads its arguments' or result's types (`signature`). Each changes when what it stands for does: a function given
 * as the same object as last build is not looked at, one that is not is compared by its role, its signature and, when a walk
 * read its summary, its summary (`same`). The memo holds while none of its reads changed since it was verified, and a build then
 * takes its result without walking (`kept`): an edit of a signature only the walks that read it decide again.
 *
 * A step persisted (`persistAs`, ADR 0025 decision 9) writes its memo to a query store: a digest of the tables, what it was given,
 * the functions it settled through the function table (the store's own objects after a restart), their summaries, its reads and
 * its result. A restarted process takes the memo while the program's tables have that digest and it is given those functions, so
 * the step is not run again from their bodies.
 */
@:nullSafety(Strict)
class IrWalkMemo<S, R> extends QueryKindBase {
	var tables:Null<IrWalkTables> = null;
	var given:Array<String> = [];
	var givenTypes:Array<Int> = [];

	/** The keys of the functions in their order, and by key the function settled last and its summary (none for a walk without). */
	var order:Array<Int> = [];

	/** The last settled function list in `order`, when all keys are distinct, for O(1) per-index identity skipping. */
	var lastFunctions:Null<Array<IrFunction>> = null;

	var functions:Array<Null<IrFunction>> = [];
	var summaries:Array<Null<S>> = [];

	/** Highest revision written into `changes`; when `<= verified`, `kept` skips scanning `reads`. */
	var maxChangedRevision = 0;

	/** Whether two summaries of a function say the same to the walk. */
	final same:(S, S) -> Bool;

	/** What reads a function's summary in the build under way (`settle`), for `--check-reuse`. */
	var reader:Null<IrFunction->S> = null;

	/** The memo: the result, the keys its walk read (key 0 first), and the revision it was last verified at. */
	var result:Null<R> = null;

	final reads:Array<Int> = [];
	var verified = 0;
	var recording = false;

	/** `--check-reuse` in the walk under way: each summary it reads is read again from its function and compared. */
	var checking = false;

	/**
	 * By key, the walk that last read the function's keys, shifted left by two, and which it read (1 its summary, 2 its signature),
	 * so a walk records each read once.
	 */
	var readMarks:Array<Int> = [];

	var walks = 0;

	/** How a persisted memo is written to a store and read back (`persistAs`); null for a memo a new process starts without. */
	var table:Null<compiler.ir.codec.IrFunctionTable> = null;

	var writeSummary:Null<(S, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void> = null;
	var readSummary:Null<(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> S> = null;
	var writeResult:Null<(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void> = null;
	var readResult:Null<(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> R> = null;

	/** Looks up a changed function's previous summary from its persisted `IrFunctionValues` (`persistResultAs`). */
	var lookupSummary:Null<IrFunction->Null<S>> = null;

	/** The digest of the tables of a memo a store gave, until a build compares its program's tables with it (`settle`). */
	var storedTables:Null<haxe.io.Bytes> = null;

	/** The revision the memo last changed at (its tables, what it was given, a function settled, its result), for `save`. */
	var changedIn = 0;

	public function new(name:String, @:escaping same:(S, S) -> Bool) {
		super(name);
		this.same = same;
		settled = true;
		changes.push(0);
	}

	/** Writes the memo to query stores with these codecs, its functions and types through `table`. */
	public function persistAs(table:compiler.ir.codec.IrFunctionTable,
			@:escaping writeSummary:(S, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readSummary:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> S,
			@:escaping writeResult:(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readResult:(compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreReader) -> R):IrWalkMemo<S, R> {
		// One memo, whose keys only it reads.
		keyIdentity = compiler.query.QueryStore.QueryKeyIdentity.unnamed();
		this.table = table;
		this.writeSummary = writeSummary;
		this.readSummary = readSummary;
		this.writeResult = writeResult;
		this.readResult = readResult;
		return this;
	}

	/**
	 * Writes the memo to query stores without duplicating per-function summaries: when `lookupSummary` is given, a changed
	 * function's previous summary is looked up lazily from its persisted `IrFunctionValues`; when null, the walk has no summaries.
	 */
	public function persistResultAs(table:compiler.ir.codec.IrFunctionTable,
			lookupSummary:Null<IrFunction->Null<S>>,
			@:escaping writeResult:(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readResult:(compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreReader) -> R):IrWalkMemo<S, R> {
		keyIdentity = compiler.query.QueryStore.QueryKeyIdentity.unnamed();
		this.table = table;
		this.lookupSummary = lookupSummary;
		this.writeResult = writeResult;
		this.readResult = readResult;
		return this;
	}

	override function supportsLazyLoad():Bool
		return true;

	override function requiredTable():Null<compiler.query.QueryStore.QueryObjectTable>
		return table;

	override function finishLoad():Void
		settled = true;

	/**
	 * Brings each key up to date with `program`, the walk's `functions` in order, what its caller gives it as names and type ids, and,
	 * with `read`, the functions' summaries.
	 */
	public function settle(database:QueryDatabase, program:IrProgram, functions:Array<IrFunction>, given:Array<String>,
			givenTypes:Array<Int>, read:Null<IrFunction->S>):Void {
		ensureLoaded();
		// A memo verified in this revision is told apart from what changes now by a revision of its own.
		var revision = verified == database.revision ? database.advance() : database.revision,
			known = tables,
			whole = false;
		reader = read;
		if (known == null || !known.holds(program)) {
			var made = new IrWalkTables(program), stored = storedTables;
			tables = made;
			storedTables = null;
			// A memo a store gave holds for tables with the digest it was written with.
			if (known != null || !sameDigest(stored, made)) {
				changedIn = revision;
				whole = true;
			}
		}
		if (!IrObjectTools.sameNames(given, this.given) || !IrTypeIds.sameList(givenTypes, this.givenTypes)) {
			this.given = given;
			this.givenTypes = givenTypes;
			changedIn = revision;
			whole = true;
		}
		var order = this.order, kept = this.functions, count = functions.length;
		if (count != order.length)
			whole = true;
		var prev = lastFunctions;
		if (!whole && prev != null && prev.length == count) {
			var prevList:Array<IrFunction> = prev, prevCopied = false;
			for (index in 0...count) {
				var fn = functions[index];
				if (fn == prevList[index])
					continue;
				var key = fn.symbol.functionKey();
				if (!whole && order[index] != key)
					whole = true;
				if (key >= kept.length) {
					var named = compiler.ir.model.IrSymbol.functionKeysGiven(), length = named + (named >> 4);
					if (key >= length)
						length = key + 1;
					kept.resize(length);
					QueryRead.extend(readMarks, length);
					QueryRead.extend(changes, 2 * length + 1);
				}
				if (read != null && key >= summaries.length)
					summaries.resize(kept.length);
				var last = kept[key];
				if (last == fn)
					continue;
				if (last == null || !IrWalkTables.sameRole(fn, last))
					whole = true;
				else if (!IrWalkTables.sameSignature(fn, last)) {
					changes[2 * key + 2] = revision;
					if (revision > maxChangedRevision)
						maxChangedRevision = revision;
				}
				if (read != null) {
					var before = summaries[key];
					if (before == null && lookupSummary != null && last != null)
						before = lookupSummary(last);
					if (before == null) {
						changes[2 * key + 1] = revision;
						if (revision > maxChangedRevision)
							maxChangedRevision = revision;
					} else {
						var now = read(fn);
						summaries[key] = now;
						if (!same(before, now)) {
							changes[2 * key + 1] = revision;
							if (revision > maxChangedRevision)
								maxChangedRevision = revision;
						}
					}
				}
				kept[key] = fn;
				if (!whole) {
					if (!prevCopied) {
						prevList = prevList.copy();
						lastFunctions = prevList;
						prevCopied = true;
					}
					prevList[index] = fn;
				}
				changedIn = revision;
			}
		} else {
			for (index in 0...count) {
				var fn = functions[index], key = fn.symbol.functionKey();
				if (!whole && order[index] != key)
					whole = true;
				if (key >= kept.length) {
					// As long as the names numbered, with a little room: half again would leave a third of each column empty.
					var named = compiler.ir.model.IrSymbol.functionKeysGiven(), length = named + (named >> 4);
					if (key >= length)
						length = key + 1;
					kept.resize(length);
					QueryRead.extend(readMarks, length);
					QueryRead.extend(changes, 2 * length + 1);
				}
				if (read != null && key >= summaries.length)
					summaries.resize(kept.length);
				var last = kept[key];
				if (last == fn)
					continue;
				if (last == null || !IrWalkTables.sameRole(fn, last))
					whole = true;
				else if (!IrWalkTables.sameSignature(fn, last)) {
					changes[2 * key + 2] = revision;
					if (revision > maxChangedRevision)
						maxChangedRevision = revision;
				}
				// The summary is found before the function is kept: this walk's own, of the function it held, is not `fn`'s. A function
				// whose summary no walk read gets one only when a walk reads it (`summary`): nothing read the one it had.
				if (read != null) {
					var before = summaries[key];
					if (before == null && lookupSummary != null && last != null)
						before = lookupSummary(last);
					if (before == null) {
						changes[2 * key + 1] = revision;
						if (revision > maxChangedRevision)
							maxChangedRevision = revision;
					} else {
						var now = read(fn);
						summaries[key] = now;
						if (!same(before, now)) {
							changes[2 * key + 1] = revision;
							if (revision > maxChangedRevision)
								maxChangedRevision = revision;
						}
					}
				}
				kept[key] = fn;
				changedIn = revision;
			}
		}
		if (!whole)
			return;
		changes[0] = revision;
		if (revision > maxChangedRevision)
			maxChangedRevision = revision;
		var now = [for (fn in functions) fn.symbol.functionKey()];
		// A function the program lost, in the old order and not in the new one, is let go.
		if (order.length > 0) {
			var lost:Array<Int> = [];
			QueryRead.extend(lost, kept.length);
			for (key in order)
				lost[key] = 1;
			for (key in now)
				lost[key] = 0;
			for (key in order)
				if (lost[key] != 0) {
					kept[key] = null;
					if (key < summaries.length)
						summaries[key] = null;
					changes[2 * key + 1] = revision;
					changes[2 * key + 2] = revision;
				}
		}
		this.order = now;
		var distinct = true;
		for (index in 0...count)
			if (kept[now[index]] != functions[index]) {
				distinct = false;
				break;
			}
		lastFunctions = distinct ? functions.copy() : null;
	}

	/**
	 * Settles the walk's reads (`settle`), and returns the memo's result when none of what its walk read changed since, verified now;
	 * else null, and the caller walks between `begin` and `end`.
	 */
	public function kept(database:QueryDatabase, program:IrProgram, functions:Array<IrFunction>, given:Array<String>,
			givenTypes:Array<Int>, read:Null<IrFunction->S>):Null<R> {
		settle(database, program, functions, given, givenTypes, read);
		var known = result;
		if (known == null)
			return null;
		if (maxChangedRevision > verified)
			for (key in reads)
				if (changes[key] > verified)
					return null;
		verified = database.revision;
		reader = null;
		return known;
	}

	/** Whether `tables` have the digest `stored`. */
	static function sameDigest(stored:Null<haxe.io.Bytes>, tables:IrWalkTables):Bool
		return stored != null && stored.compare(tables.digest()) == 0;

	/** Starts a walk: the keys read until `end` are the memo's. */
	public function begin(database:QueryDatabase):Void {
		ensureLoaded();
		checking = database.checkReuse;
		walks++;
		reads.truncate(0);
		reads.push(0);
		recording = true;
	}

	/** Ends the walk `begin` started, with its result. */
	public function end(database:QueryDatabase, value:R):Void {
		result = value;
		verified = database.revision;
		changedIn = verified;
		recording = false;
		reader = null;
	}

	/** The summary this walk settled for `fn`, whose key is `key`, when it settled that object, else null. */
	public function settledSummary(key:Int, fn:IrFunction):Null<S> {
		ensureLoaded();
		return key < summaries.length && functions[key] == fn ? summaries[key] : null;
	}

	/** The summary of `fn`, one of the functions settled, recorded as a read of the walk under way. */
	public function summary(fn:IrFunction):S {
		ensureLoaded();
		var key = settledKey(fn, "summary"), known = key < summaries.length ? summaries[key] : null, read = reader;
		if (known == null) {
			if (read == null || key >= summaries.length)
				throw new InternalError('the walk $kindName reads the summary of ${fn.name}, which it settled without one');
			summaries[key] = known = read(fn);
		} else if (checking && read != null && !same(known, read(fn)))
			throw new InternalError('--check-reuse: the walk $kindName reused a summary of ${fn.name} that differs from its instructions');
		if (recording && readMarks[key] & 1 == 0) {
			readMarks[key] |= 1;
			reads.push(2 * key + 1);
		}
		return known;
	}

	/** Records that the walk under way reads the types of the arguments and result of `fn`, one of the functions settled. */
	public function signature(fn:IrFunction):Void {
		ensureLoaded();
		var key = settledKey(fn, "signature");
		if (recording && readMarks[key] & 2 == 0) {
			readMarks[key] |= 2;
			reads.push(2 * key + 2);
		}
	}

	/** The key of `fn`, which the walk must have settled as that object; a walk reads its `what` (`summary`, `signature`). */
	function settledKey(fn:IrFunction, what:String):Int {
		var key = fn.symbol.functionKey();
		if (key >= functions.length || functions[key] != fn)
			throw new InternalError('the walk $kindName reads the $what of ${fn.name}, which it did not settle');
		if (recording && readMarks[key] >> 2 != walks)
			readMarks[key] = walks << 2;
		return key;
	}

	override public function changedAt(database:QueryDatabase, key:Int):Int {
		ensureLoaded();
		return key < changes.length ? changes[key] : database.revision;
	}

	override public function describe(key:Int):String
		return kindName + "(" + (key == 0 ? "program" : (key & 1 == 1 ? "summary of " : "signature of ")
			+ compiler.ir.model.IrSymbol.ofFunctionKey((key - 1) >> 1).name) + ")";

	override function changedSince(since:Int):Bool
		return pendingDatabase == null && table != null && changedIn > since;

	/**
	 * Writes the memo: whether there is one, then the digest of its tables, what it was given, its functions in order (each by its
	 * version, with its summary when it has one), its reads by their places in that order, and its result.
	 */
	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {
		var table = this.table, writeSummary = this.writeSummary, writeResult = this.writeResult, known = result;
		if (table == null || writeResult == null)
			return;
		var tables = this.tables, digest = tables != null ? tables.digest() : storedTables;
		if (known == null || digest == null) {
			output.int(0);
			return;
		}
		output.int(1);
		output.bytes(digest);
		output.int(given.length);
		for (name in given)
			output.text(name);
		output.int(givenTypes.length);
		for (id in givenTypes)
			output.int(table.typeIndex(IrTypeIds.type(id)));
		var places:Array<Int> = [];
		QueryRead.extend(places, functions.length);
		output.int(order.length);
		for (index in 0...order.length) {
			var key = order[index], fn = functions[key];
			if (fn == null)
				throw new InternalError('the walk $kindName writes a function it did not settle');
			places[key] = index;
			table.version(fn.version, output);
			if (writeSummary != null) {
				var summary = key < summaries.length ? summaries[key] : null;
				output.int(summary == null ? 0 : 1);
				if (summary != null)
					writeSummary(summary, table, output);
			}
		}
		output.int(reads.length);
		for (read in reads)
			output.int(read == 0 ? 0 : 2 * places[(read - 1) >> 1] + ((read - 1) & 1) + 1);
		writeResult(known, table, output);
	}

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void
		loadedMemosAt = input.tell();

	/** Takes the memo a segment wrote; one naming a function the store does not hold is no memo. */
	override function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {
		var table = this.table, readSummary = this.readSummary, readResult = this.readResult;
		if (table == null || readResult == null)
			throw new InternalError('query kind $kindName is not persisted');
		input.seek(loadedMemosAt);
		clear();
		if (input.int() == 0)
			return;
		var digest = input.bytes(),
			given = [for (_ in 0...input.int()) input.text()],
			givenTypes = [for (_ in 0...input.int()) IrTypeIds.id(table.typeAt(input.int()))],
			count = input.int(),
			loadedList:Array<Null<IrFunction>> = [],
			loadedSummaries:Array<Null<S>> = [],
			valid = true,
			maxKey = -1;
		loadedList.resize(count);
		order.resize(count);
		if (readSummary != null)
			loadedSummaries.resize(count);
		for (index in 0...count) {
			var fn = table.loadedFunction(input);
			if (fn == null)
				valid = false;
			else {
				loadedList[index] = fn;
				var key = fn.symbol.functionKey();
				order[index] = key;
				if (key > maxKey)
					maxKey = key;
			}
			if (readSummary != null)
				loadedSummaries[index] = input.int() == 0 ? null : readSummary(table, input);
		}
		var readCount = input.int();
		if (valid) {
			reads.resize(readCount);
			for (i in 0...readCount) {
				var place = input.int();
				reads[i] = place == 0 ? 0 : 2 * order[(place - 1) >> 1] + ((place - 1) & 1) + 1;
			}
		} else {
			for (_ in 0...readCount)
				input.int();
		}
		var value = readResult(table, input);
		if (!valid) {
			order = [];
			reads.truncate(0);
			return;
		}
		var named = compiler.ir.model.IrSymbol.functionKeysGiven(), length = named + (named >> 4);
		if (maxKey >= length)
			length = maxKey + 1;
		functions.resize(length);
		if (readSummary != null)
			summaries.resize(length);
		QueryRead.extend(readMarks, length);
		QueryRead.extend(changes, 2 * length + 1);
		var distinct = true;
		for (index in 0...count) {
			var key = order[index], fn:IrFunction = cast loadedList[index];
			if (functions[key] != null)
				distinct = false;
			functions[key] = fn;
			if (readSummary != null)
				summaries[key] = loadedSummaries[index];
		}
		lastFunctions = distinct ? cast loadedList : null;
		maxChangedRevision = 0;
		storedTables = digest;
		this.given = given;
		this.givenTypes = givenTypes;
		// Its reads changed at revision 0, before every change a build stamps (`settle`), and it was verified then.
		result = value;
	}

	public function clear():Void {
		cancelPendingLoad();
		settled = true;
		storedTables = null;
		changedIn = 0;
		tables = null;
		given = [];
		givenTypes = [];
		order = [];
		lastFunctions = null;
		functions = [];
		summaries = [];
		maxChangedRevision = 0;
		readMarks = [];
		result = null;
		reader = null;
		reads.truncate(0);
		verified = 0;
		changes.resize(1);
		changes[0] = 0;
	}
}

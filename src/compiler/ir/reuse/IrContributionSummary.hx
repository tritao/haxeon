package compiler.ir.reuse;

import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrFunction;
import compiler.query.NarrowColumn;

/**
 * What a whole-program step reads of each function, as a summary of the session's database (`QuerySummary`): each function, by its
 * name's number, contributes the items it names (the dispatchers it calls, the enums it mentions), each interned to a key by its
 * text, and the step reads the items some function names (`collect`). A function given as the same object as last run keeps its
 * contribution without being read (`QuerySummary.holdsFrom`, by `IrFunction.version`), so a run costs a compare per function and the
 * reading of those that changed. A step that runs at two places in the pipeline has a summary for each, as their functions differ.
 */
class IrContributionSummary<T> {
	final keys:compiler.query.QuerySummary;

	/** The items' keys by text, and the items and their texts by key: a key is never given to another item. */
	final ids:SymbolMap<Int> = new SymbolMap();

	final items:Array<T> = [];
	final texts:Array<String> = [];

	/** The contribution of every function that names nothing, most of them: one array, not one each. */
	final none:Array<Int> = [];

	/**
	 * The functions last collected, by place: each one's key and version, for skipping unchanged runs without rescanning all
	 * contributors. A version names one function object, so the functions themselves are not held: a step that answers from a
	 * cache collects nothing, and would keep every function an edit replaced since.
	 */
	var lastKeys:Null<NarrowColumn> = null;

	var lastVersions = new NarrowColumn();

	/** The items `collect` last gave, and the revision of the whole set (`keys.changedAt`) they are of. */
	var lastItems:Null<Array<T>> = null;

	var lastItemsAt = 0;

	/** The stage run (`IrStageRun.number`) whose functions `lastKeys`/`lastVersions` hold, or 0. */
	var lastRun = 0;

	/** Where the build under way notes what is compared here, set by the session (`IrStageMemos.startBuild`). */
	public var visits:Null<IrStageVisits> = null;

	public function new(keys:compiler.query.QuerySummary)
		this.keys = keys;

	/**
	 * Writes the summary to a store with the functions of `table`: a contributor by its function's key, what it was made from as
	 * that function's version, and an item by its text and `codec` (ADR 0025 decision 9).
	 */
	public function persist(table:compiler.ir.codec.IrFunctionTable, codec:IrSummaryItems<T>):Void
		keys.persistAs(IrStageMemos.functionKeyIdentity, (key, output) -> output.text(texts[key]), input -> {
			// A key a store names takes its item when the segment's memos load, after its tables (`awaited`).
			var text = input.text(), known = ids.get(SymbolTable.intern(text));
			if (known != null)
				return known;
			var key = intern(text, cast null);
			awaited.set(key, true);
			return key;
		}, (key, output) -> codec.write(items[key], table, output), (key, input) -> {
			var item = codec.read(table, input, texts[key]);
			if (awaited.remove(key))
				items[key] = item;
		}, (version, output) -> table.version(version, output), input -> table.loadedVersion(input), table);

	/** The keys a store named that this process had not, until their items are read. */
	final awaited:Map<Int, Bool> = [];

	function intern(text:String, item:T):Int {
		var key = items.length;
		items.push(item);
		texts.push(text);
		ids.set(SymbolTable.intern(text), key);
		return key;
	}

	/**
	 * The items some function of `functions` names, each once, in the order of their keys: `read` gives what one function names, in
	 * the order it names them, and `text` an item's identity. With `checks` a kept contribution is read again and compared. The
	 * order is not the program's, so a caller orders what it makes of them itself. With `memos`, the functions whose contribution
	 * is not held are read on the IR threads (`IrStageMemos.readMisses`); `reader` gives a thread its `read`, where `read` itself
	 * uses what only one thread may.
	 */
	public function collect(database:compiler.query.QueryDatabase, functions:Array<IrFunction>,
			@:escaping read:(IrFunction) -> std.collections.ReadonlyArray<T>,
			text:(T) -> String, checks:Bool, what:String,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun, ?memos:IrStageMemos,
			?reader:() -> ((IrFunction) -> std.collections.ReadonlyArray<T>)):Array<T> {
		refresh(database, functions, read, text, checks, what, run, memos, reader);
		return named(database, checks);
	}

	/**
	 * What `collect` does before it gives the items: brings every function's contribution up to date. Returns the revision of the
	 * set of items some function names when that set is of an earlier revision, and so can be told by it from another one, or 0:
	 * a caller that holds what it made of the items of that revision needs no copy of them (`named`).
	 */
	public function refresh(database:compiler.query.QueryDatabase, functions:Array<IrFunction>,
			@:escaping read:(IrFunction) -> std.collections.ReadonlyArray<T>,
			text:(T) -> String, checks:Bool, what:String,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun, ?memos:IrStageMemos,
			?reader:() -> ((IrFunction) -> std.collections.ReadonlyArray<T>)):Int {
		var summary = keys;
		var prevKeys = lastKeys, prevVersions = lastVersions;
		var count = functions.length, noted = visits;
		var fastChanged = (!checks && prevKeys != null && prevKeys.length == count
			&& run != null && run.since != 0 && run.since == lastRun) ? run.changed : null;
		if (noted != null)
			noted.add(what, count, fastChanged != null ? fastChanged.length : count);
		if (!checks && prevKeys != null && prevKeys.length == count) {
			var dirty:Null<Array<Int>> = null;
			var canPatch = true;
			if (fastChanged != null) {
				for (index in fastChanged) {
					var fn = functions[index];
					if (fn.version == prevVersions[index])
						continue;
					if (fn.symbol.functionKey() != prevKeys[index]) {
						canPatch = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(index);
				}
			} else {
				for (index in 0...count) {
					var fn = functions[index];
					if (fn.version == prevVersions[index])
						continue;
					if (fn.symbol.functionKey() != prevKeys[index]) {
						canPatch = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(index);
				}
			}
			if (canPatch) {
				if (dirty != null) {
					var ahead = readAhead(functions, dirty, memos, reader ?? () -> read);
					for (index in dirty) {
						var fn = functions[index], key = fn.symbol.functionKey();
						if (!summary.hasFrom(key, fn.version))
							summary.updateExisting(database, key, keysOf(ahead.get(index) ?? read(fn), text),
								fn.version);
						prevVersions[index] = fn.version;
					}
				}
				lastRun = run == null ? 0 : run.number;
				return settledRevision(database);
			}
		}
		summary.open(database);
		var ahead = readAhead(functions, null, memos, reader ?? () -> read);
		for (index in 0...count) {
			var fn = functions[index], key = fn.symbol.functionKey();
			if (summary.holdsFrom(database, key, fn.version)) {
				if (checks && !sameKeys(summary.contribution(key), keysOf(read(fn), text)))
					throw new compiler.core.InternalError('--check-reuse: the $what reused for ${fn.name} differ from its code');
				continue;
			}
			summary.contribute(database, key, keysOf(ahead.get(index) ?? read(fn), text), fn.version);
		}
		summary.close(database);
		var keysNow = new NarrowColumn(), versions = new NarrowColumn();
		keysNow.reserve(count);
		versions.reserve(count);
		for (fn in functions) {
			keysNow.push(fn.symbol.functionKey());
			versions.push(fn.version);
		}
		lastKeys = keysNow;
		lastVersions = versions;
		lastRun = run == null ? 0 : run.number;
		return settledRevision(database);
	}

	function settledRevision(database:compiler.query.QueryDatabase):Int {
		var at = keys.changedAt(database, 0);
		return at < database.revision ? at : 0;
	}

	/** The read of the whole set of items, as `named` records it, for a caller that takes it by its revision (`refresh`). */
	public function readSet(database:compiler.query.QueryDatabase):Void
		database.record(keys, 0);

	/**
	 * The items some function names, in the order of their keys, in an array of the caller's own. While no item joined or left
	 * them it is a copy of the last one, made without reading the summary's keys one by one.
	 */
	public function named(database:compiler.query.QueryDatabase, checks:Bool):Array<T> {
		var at = keys.changedAt(database, 0), held = lastItems;
		if (held != null && at == lastItemsAt && at < database.revision) {
			// The read of the whole set, as `keys` records it.
			database.record(keys, 0);
			if (checks && !sameItems(held, [for (key in keys.keys(database)) items[key]]))
				throw new compiler.core.InternalError("--check-reuse: the items kept from a summary differ from its keys'");
			return held.copy();
		}
		var made = [for (key in keys.keys(database)) items[key]];
		lastItems = made.copy();
		lastItemsAt = at;
		return made;
	}

	static function sameItems<T>(left:Array<T>, right:Array<T>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/**
	 * What `reader` reads of those of `functions` at `places` (all of them when null) that no contribution is held of, by place,
	 * where they are read ahead (`IrStageMemos.readMisses`, whose contract it follows): `collect` passes exactly the places it goes
	 * on to visit, and `QuerySummary.hasFrom` decodes nothing. The summary's memos are loaded by then (`QuerySummary.open`, or the
	 * earlier collection that left `lastKeys`).
	 */
	function readAhead(functions:Array<IrFunction>, places:Null<Array<Int>>, memos:Null<IrStageMemos>,
			@:escaping reader:() -> ((IrFunction) -> std.collections.ReadonlyArray<T>)):Map<Int, std.collections.ReadonlyArray<T>> {
		var read:Map<Int, std.collections.ReadonlyArray<T>> = [],
			count = places == null ? functions.length : places.length;
		if (memos == null || count < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS)
			return read;
		var missed:Array<IrFunction> = [], at:Array<Int> = [];
		for (position in 0...count) {
			var index = places == null ? position : places[position], fn = functions[index];
			if (!keys.hasFrom(fn.symbol.functionKey(), fn.version)) {
				missed.push(fn);
				at.push(index);
			}
		}
		var made = memos.readMisses(missed, reader);
		if (made != null)
			for (position in 0...missed.length) {
				var named = made[position];
				if (named != null)
					read.set(at[position], named);
			}
		return read;
	}

	/**
	 * Brings `fn`'s contribution up to date, given that every other function's is and that `fn` gave one last run: what `collect`
	 * does for it, in the time of the one function.
	 */
	public function update(database:compiler.query.QueryDatabase, fn:IrFunction,
			read:(IrFunction) -> std.collections.ReadonlyArray<T>, text:(T) -> String):Void {
		var key = fn.symbol.functionKey();
		if (keys.hasFrom(key, fn.version))
			return;
		keys.updateExisting(database, key, keysOf(read(fn), text), fn.version);
		// The versions by place are the last collection's: one the function goes back to would read as unchanged.
		lastKeys = null;
		lastRun = 0;
	}

	/** Holds what was last collected in as few bytes as it fits, between builds. */
	public function narrow():Void {
		var last = lastKeys, versions = IrFunction.versionsGiven();
		if (last != null)
			last.narrow();
		lastVersions.narrowTo(versions);
		keys.narrowFrom(versions);
	}

	/** The revision at which an item last joined or left those some function names. */
	public function changedAt(database:compiler.query.QueryDatabase):Int
		return keys.changedAt(database, 0);

	/** The keys of the items `fn` named when last collected (`collect`), in the order it named them; read each with `item`. */
	public function namedBy(fn:IrFunction):std.collections.ReadonlyArray<Int> {
		var named = keys.contribution(fn.symbol.functionKey());
		return named == null ? none : named;
	}

	/** The item `key` stands for (`namedBy`). */
	public inline function item(key:Int):T
		return items[key];

	function keysOf(named:std.collections.ReadonlyArray<T>, text:(T) -> String):Array<Int>
		return named.length == 0 ? none : [for (item in named) {
			var identity = text(item), known = ids.get(SymbolTable.intern(identity));
			known != null ? known : intern(identity, item);
		}];

	static function sameKeys(left:Null<std.collections.ReadonlyArray<Int>>, right:Array<Int>):Bool {
		if (left == null || left.length != right.length)
			return false;
		for (index in 0...right.length)
			if (left[index] != right[index])
				return false;
		return true;
	}
}

interface IrSummaryDeclaration {
	function name():String;
	function register(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):IrContributionSummary<Dynamic>;
}

/**
 * A contribution summary (`IrContributionSummary`), declared once by the step that reads it: its name and how its items are written
 * to a store (`IrSummaryItems`). A step that runs at two places in the pipeline declares one for each.
 */
class IrSummaryKey<T> implements IrSummaryDeclaration {
	final kindName:String;
	final items:IrSummaryItems<T>;

	public function new(kindName:String, items:IrSummaryItems<T>) {
		this.kindName = kindName;
		this.items = items;
	}

	public function name():String
		return kindName;

	public function register(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):IrContributionSummary<Dynamic> {
		var made = new IrContributionSummary<T>(database.register(new compiler.query.QuerySummary(kindName), Decides));
		made.persist(table, items);
		return cast made;
	}

	/** The session's summary. */
	public inline function of(memos:IrStageMemos):IrContributionSummary<T>
		return cast memos.summaryNamed(kindName);
}

package compiler.ir.pipeline;

import compiler.core.IntColumn;
import compiler.ir.IrFunction;
import compiler.ir.IrSymbol;
import compiler.ir.analysis.IrEntryPrune;

/**
 * A by-name view of a list of functions, a stage's input or a pass's own, kept in a column by the number of each function's name
 * (`IrSymbol.functionKey`): no table of names is made per pass. After the early prune (`IrEntryPrune`) a lookup of a name the prune
 * removed is a decision made on a function that is no longer there; with `--check-reuse` it throws, naming the pass and the name. A
 * pass that needs a function the prune would remove must ask for it by (type, operation) through `IrProviders` instead, so the walk
 * reaches it.
 */
class IrFunctionIndex {
	final pass:String;
	final column:IrFunctionColumn;

	/** One-based positions for a stage whose input names have stayed in order. Never includes this view's additions. */
	var positions:Null<IntColumn>;
	final inputCount:Int;

	/** The functions this view indexes on its first lookup. */
	final functions:Array<IrFunction>;

	/** How many more lookups scan `functions` before they are indexed (`sparse`). */
	var scans = 0;

	/** What `add` gave besides `functions`, written with them. */
	var added:Null<Array<IrFunction>> = null;

	/** The column's fill this view wrote (`IrFunctionColumn.fill`); 0 before the first lookup. */
	var fill = 0;

	/**
	 * A view backed by the session's column or a private one. Supply `positions` only for a stage that has proved
	 * the same input names in the same order. An empty array starts a new index on the first lookup.
	 */
	public function new(pass:String, functions:Array<IrFunction>, ?column:IrFunctionColumn, ?positions:IntColumn) {
		this.positions = positions;
		this.inputCount = functions.length;
		this.pass = pass;
		this.functions = functions;
		this.column = column == null ? new IrFunctionColumn() : column;
	}

	/**
	 * A view for a pass that may look up only a few names: its first `SPARSE_SCANS` lookups scan `functions`, and indexes them
	 * after that. It answers as any other view does.
	 */
	public static function sparse(pass:String, functions:Array<IrFunction>):IrFunctionIndex {
		var index = new IrFunctionIndex(pass, functions);
		index.scans = SPARSE_SCANS;
		return index;
	}

	static inline final SPARSE_SCANS = 4;

	/** The last of `functions` named `name`, as the column holds it. */
	function scan(name:String):Null<IrFunction> {
		var symbol = IrSymbol.known(name);
		if (symbol == null)
			return null;
		var index = inputCount - 1;
		while (index >= 0) {
			var fn = functions[index];
			if (fn.symbol == symbol)
				return fn;
			index--;
		}
		return null;
	}

	/**
	 * A view of `functions` and, over them, `more`: a few helpers join a program's functions without a copy of the list, and nothing
	 * is indexed before a lookup.
	 */
	public static function over(pass:String, functions:Array<IrFunction>, more:Array<IrFunction>):IrFunctionIndex {
		var index = new IrFunctionIndex(pass, functions);
		index.added = more.copy();
		return index;
	}

	/** Populates the index eagerly so concurrent reads from parallel passes never race on lazy initialization. */
	public function materialize():Void {
		var index = positions;
		if (index != null) {
			if (index.length == 0)
				indexPositions(index);
		} else if (fill == 0 || column.fill != fill)
			write();
	}

	function indexPositions(index:IntColumn):Void {
		// Asked for first, so that every number is given before the column is sized.
		for (i in 0...inputCount)
			functions[i].symbol.functionKey();
		index.resize(IrSymbol.functionKeysGiven());
		for (i in 0...inputCount) {
			var key = functions[i].symbol.functionKey();
			if (key >= index.length)
				index.resize(key + 1 + (key >> 1));
			index[key] = i + 1;
		}
	}

	inline function lookup(key:Int):Null<IrFunction> {
		var index = positions;
		if (index == null)
			return column.at(key);
		var position = key < 0 || key >= index.length ? 0 : index[key];
		return position == 0 ? null : functions[position - 1];
	}

	function write():Void {
		fill = column.start();
		for (fn in functions)
			column.put(fn.symbol.functionKey(), fn);
		var extra = added;
		if (extra != null)
			for (fn in extra)
				column.put(fn.symbol.functionKey(), fn);
	}

	/** The function `name`, without the prune's check (`get`). */
	public function find(name:String):Null<IrFunction> {
		if (scans > 0 && fill == 0 && added == null) {
			scans--;
			return scan(name);
		}
		// Written first: writing gives the functions' names their symbols and numbers.
		materialize();
		var symbol = IrSymbol.known(name);
		return symbol == null ? null : lookup(symbol.givenFunctionKey());
	}

	public function get(name:String):Null<IrFunction> {
		var fn = find(name);
		if (fn == null)
			IrEntryPrune.noteLookup(pass, name);
		return fn;
	}

	/** The function for `symbol`, without the prune's check (`getSymbol`), avoiding a string table lookup. */
	public function findSymbol(symbol:IrSymbol):Null<IrFunction> {
		materialize();
		return lookup(symbol.givenFunctionKey());
	}

	/** The function for `symbol`, with the prune's check (`get`), avoiding a string table lookup. */
	public function getSymbol(symbol:IrSymbol):Null<IrFunction> {
		var fn = findSymbol(symbol);
		if (fn == null)
			IrEntryPrune.noteLookup(pass, symbol.name);
		return fn;
	}

	/** The function whose name's number is `key` (`IrSymbol.functionKey`), without the prune's check; null for -1. */
	public function at(key:Int):Null<IrFunction> {
		materialize();
		return lookup(key);
	}

	/** Whether `fn` is the function the view holds for its name, the list's last of that name. */
	public function holds(fn:IrFunction):Bool
		return at(fn.symbol.functionKey()) == fn;

	public function exists(name:String):Bool {
		var found = find(name) != null;
		if (!found)
			IrEntryPrune.noteLookup(pass, name);
		return found;
	}

	/** Indexes `fn` too, by its name. */
	public function add(fn:IrFunction):Void {
		var extra = added;
		if (extra == null)
			added = extra = [];
		extra.push(fn);
		// An addition belongs to this view alone. Switch to the ordinary column before publishing it.
		positions = null;
		materialize();
		column.put(fn.symbol.functionKey(), fn);
	}
}

/**
 * Functions by the number of their names, for one list at a time. From the second list on, each entry carries the fill that wrote
 * it, so starting a fill forgets every earlier entry without clearing it, and the storage is kept from one list to the next; a
 * column that only ever holds one list (a pass's own) has no fills. A session keeps one (`IrStageMemos.functions`) that the stages'
 * views and the HashLink backend's share, so a warm build allocates none. It holds at most one function per number, and between
 * builds only those of the list last written (`forgetEarlier`).
 */
class IrFunctionColumn {
	final byKey:Array<Null<IrFunction>> = [];

	/** The fill that wrote each entry, once a second list was written; entries an earlier fill wrote read as absent. */
	var fills:Null<Array<Int>> = null;

	public var fill(default, null) = 0;

	public function new() {}

	/** Starts a fill, sized to every number given so far; returns its number. */
	public function start():Int {
		var count = IrSymbol.functionKeysGiven();
		if (byKey.length < count)
			// With room, as an edit gives a few new numbers: a column made as long as the count would be copied at each.
			byKey.resize(count + (count >> 5));
		if (fill > 0) {
			var known = fills;
			if (known == null)
				fills = known = [];
			if (known.length < byKey.length)
				known.resize(byKey.length);
		}
		return ++fill;
	}

	public inline function put(key:Int, fn:IrFunction):Void {
		if (key >= byKey.length)
			grow(key + 1 + (key >> 1));
		byKey[key] = fn;
		var known = fills;
		if (known != null)
			known[key] = fill;
	}

	function grow(size:Int):Void {
		byKey.resize(size);
		var known = fills;
		if (known != null)
			known.resize(size);
	}

	/** Lets go of the functions of the lists before the last, which read as absent: those of a program that lost them would stay. */
	public function forgetEarlier():Void {
		var known = fills;
		if (known == null)
			return;
		for (key in 0...byKey.length)
			if (known[key] != fill)
				byKey[key] = null;
	}

	public inline function at(key:Int):Null<IrFunction> {
		var known = fills;
		return key < 0 || key >= byKey.length ? null : known == null || known[key] == fill ? byKey[key] : null;
	}
}

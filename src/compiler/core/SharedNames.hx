package compiler.core;

import compiler.core.Symbol.SymbolTable;

/**
 * Makes equal names of what a session keeps between builds one string: every parse, scan and typing makes the names it writes down
 * anew. A name that is a symbol's is the symbol table's text of it, which the process holds anyway; any other is the first one seen.
 * Used for one pass over what is kept, on one thread.
 */
class SharedNames {
	final seen:Map<String, String> = [];

	public function new() {}

	/** The string to hold for `name`. */
	public function of(name:String):String {
		var symbol = SymbolTable.known(name);
		if (!symbol.isNone())
			return symbol.name();
		var known = seen.get(name);
		if (known != null)
			return known;
		seen.set(name, name);
		ColdArena.keepText(name);
		return name;
	}

	/** Puts the strings to hold in place of `names`' own, in the list itself, which bodies may share. */
	public function within(names:Array<String>):Void {
		for (index in 0...names.length)
			names[index] = of(names[index]);
	}

	/** `names` in an array of exactly their number. */
	public function list(names:std.collections.ReadonlyArray<String>):Array<String> {
		var shared = names.copy();
		for (index in 0...shared.length)
			shared[index] = of(shared[index]);
		return shared;
	}
}

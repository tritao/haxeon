package compiler.backend.hl.incremental;

import compiler.core.Symbol.SymbolMap;

/**
 * The functions of the module a live build published, by name, as lowered for its slots, with the sections it wrote: what the
 * next live build keeps without lowering again (`HlLower.trustCache`) and patches against. It follows the assembler, so a refused
 * publication takes it back with it.
 */
class HlPublishedFunctions {
	/**
	 * The entries, by function name. A copy shares the map, so it is replaced as a whole (as lowering does) or through
	 * `setEntry`, never changed in place.
	 */
	public var entries:Map<String, HlLoweredFunction> = [];

	/** Whether `entries` may be shared with a copy, so that `setEntry` copies it first. */
	var entriesShared = false;

	/** The module sections the last live build wrote, for the next to keep the ones it writes alike (`HlSectionWriter`). */
	public var sections:Null<compiler.backend.hl.HlSectionWriter.HlSectionCache> = null;

	/**
	 * The number of the tables the functions were lowered into (`HlRelocations.serial`), which the next live build's tables extend
	 * unless something they name was renamed or redefined since: 0 then, and before any.
	 */
	public var serial = 0;

	/** What the last live build made of its declarations, which the next keeps while they read the same (`HlLoweredDeclarations`). */
	public var declarations:Null<HlRelocations.HlLoweredDeclarations> = null;

	public function new() {}

	public function copy():HlPublishedFunctions {
		var result = new HlPublishedFunctions();
		result.entries = entries;
		entriesShared = true;
		result.entriesShared = true;
		result.sections = sections;
		result.serial = serial;
		result.declarations = declarations;
		return result;
	}

	/** Sets the entry of function `name` without changing a map a copy shares. */
	public function setEntry(name:String, entry:HlLoweredFunction):Void {
		if (entriesShared) {
			entries = entries.copy();
			entriesShared = false;
		}
		entries.set(name, entry);
	}

	/** Renames functions, all at once: each key of `names` that has an entry takes the value as its name (`HlFunctionCache.rename`). */
	public function rename(names:SymbolMap<String>):Void {
		var moved:Array<HlLoweredFunction> = [], entries = this.entries.copy();
		for (from => to in names) {
			var name = from.name(), entry = entries.get(name);
			if (entry == null || name == to)
				continue;
			entries.remove(name);
			moved.push(entry.renamed(to));
		}
		for (entry in moved)
			entries.set(entry.name, entry);
		this.entries = entries;
		entriesShared = false;
		// What the last sections name by these names is another function now.
		serial = 0;
	}
}

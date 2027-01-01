package compiler.compilation;

import compiler.modules.ModuleUnits;
import compiler.modules.ModuleUnits.UnitVersion;
import compiler.types.TypedAst.FunctionOriginKind;

/** What a module's settled prune left, for a later build to take as it is (`FrontendPrunePhase.keepsPrune`). Never changed. */
class PruneEntry {
	public final parseVersion:Int;
	public final units:UnitVersion;

	/** The generated functions it keeps, which the module owns; null for none. */
	public final kept:Null<Array<String>>;

	/**
	 * `PruneIndex.generation` when a build checked every function of `kept` and indexed them, else 0: a later build that types and
	 * invalidates none of them, nor any of their origins, need not look at them one by one.
	 */
	public final indexedIn:Int;

	/** Of `kept`, those that depend on the program's units: members, specializations and shared helpers. */
	public final special:Null<Array<String>>;

	public function new(parseVersion:Int, units:UnitVersion, kept:Null<Array<String>>, indexedIn:Int = 0,
			?special:Array<String>) {
		this.parseVersion = parseVersion;
		this.units = units;
		this.kept = kept;
		this.indexedIn = indexedIn;
		this.special = special;
	}
}

/**
 * The settled prunes of the last build that pruned, one place per module of its program, in order. A value of the state a build
 * made: a build that is not taken leaves the one before, and a module a build did not prune or take has no entry in what it
 * leaves. A build that changes no entry keeps the very ledger.
 */
class PruneLedger {
	public static final EMPTY:PruneLedger = new PruneLedger([], [], null);

	public final names:Array<String>;
	final entries:Array<Null<PruneEntry>>;

	/** The program's units every entry was last confirmed under. */
	public final units:Null<ProgramUnits.ProgramUnitsMark>;

	public function new(names:Array<String>, entries:Array<Null<PruneEntry>>,
			units:Null<ProgramUnits.ProgramUnitsMark>) {
		this.names = names;
		this.entries = entries;
		this.units = units;
	}

	public function entry(index:Int):Null<PruneEntry>
		return entries[index];

	/** The entries for a build of the modules `next`, by their places there. */
	public function placedFor(next:Array<String>):PruneLedger {
		if (sameNames(next))
			return this;
		var held:Map<String, Null<PruneEntry>> = [for (index in 0...names.length) names[index] => entries[index]];
		return new PruneLedger(next.copy(), [for (name in next) held.get(name)], units);
	}

	/** This ledger with the changes of `changed` (by place), confirmed under `units`. */
	public function with(changed:Map<Int, Null<PruneEntry>>, units:ProgramUnits.ProgramUnitsMark):PruneLedger {
		var empty = true;
		for (_ in changed.keys()) {
			empty = false;
			break;
		}
		if (empty)
			return units == this.units ? this : new PruneLedger(names, entries, units);
		var next = entries.copy();
		for (index => entry in changed)
			next[index] = entry;
		return new PruneLedger(names, next, units);
	}

	function sameNames(next:Array<String>):Bool {
		if (next.length != names.length)
			return false;
		for (index in 0...next.length)
			if (next[index] != names[index])
				return false;
		return true;
	}
}

/**
 * By a kept function's name or its origin, the modules whose entry keeps it: a build looks up the few names it typed or
 * invalidated, instead of each kept function among them.
 *
 * A cache of the session, not state: it may name a module for a name its entry no longer keeps, which only has the module
 * checked in full, so neither a build that is not taken nor a rolled back one needs it undone.
 */
class PruneIndex {
	/** Changes when the index is emptied, so entries indexed before count as unindexed (`PruneEntry.indexedIn`). */
	public var generation(default, null) = 1;

	var byName:Map<String, Array<String>> = [];

	/** By module, the names its entry last indexed, and their sum: what of `size` some entry may still keep. */
	var heldBy:Map<String, Int> = [];

	var held = 0;
	var size = 0;

	public function new() {}

	/** `entry` of `module`, whose units keep the functions of `entry.kept`, indexed; `entry` itself when one has no origin. */
	public function index(module:String, entry:PruneEntry, units:ModuleUnits):PruneEntry {
		var kept = entry.kept;
		if (kept == null)
			return new PruneEntry(entry.parseVersion, entry.units, null, generation);
		var special:Array<String> = [];
		for (name in kept) {
			var fn = units.typed(name);
			if (fn == null)
				return entry;
			var origin = fn.origin;
			if (origin == null)
				return entry;
			add(name, module);
			add(origin, module);
			if (fn.physicalOwner != null || fn.originKind == FunctionOriginKind.Specialization
				|| ModuleFunctionEdges.shared(fn))
				special.push(name);
		}
		var names = kept.length * 2;
		held += names - (heldBy.get(module) ?? 0);
		heldBy.set(module, names);
		return new PruneEntry(entry.parseVersion, entry.units, kept, generation, special);
	}

	/** Adds to `affected` the modules indexed with `name`. */
	public function affectedBy(name:String, affected:Map<String, Bool>):Void {
		var known = byName.get(name);
		if (known != null)
			for (module in known)
				affected.set(module, true);
	}

	/** Names later prunes dropped stay behind: start over once they are most of the index. */
	public function trim():Void {
		if (size <= 1024 || size <= held * 4)
			return;
		byName = [];
		heldBy = [];
		held = 0;
		size = 0;
		generation++;
	}

	function add(name:String, module:String):Void {
		var known = byName.get(name);
		if (known == null)
			byName.set(name, [module]);
		else if (known[known.length - 1] != module)
			known.push(module);
		else
			return;
		size++;
	}
}

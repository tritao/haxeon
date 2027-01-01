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

	/** Whether a build has checked every function of `kept` and sorted them (`certify`). */
	public final certified:Bool;

	/**
	 * Once `certified`, those of `kept` that depend on more than the module's own units: members, specializations, shared
	 * helpers, and those made from a declaration elsewhere; null for none. A later build that types and invalidates no unit of
	 * the module has the others as the certifying build checked them.
	 */
	public final special:Null<Array<String>>;

	public function new(parseVersion:Int, units:UnitVersion, kept:Null<Array<String>>, certified:Bool = false,
			?special:Array<String>) {
		this.parseVersion = parseVersion;
		this.units = units;
		this.kept = kept;
		this.certified = certified;
		this.special = special;
	}

	/** This entry once checked against `units`, the module's; itself when a function of `kept` has no origin. */
	public function certify(units:ModuleUnits):PruneEntry {
		var kept = this.kept;
		if (kept == null)
			return new PruneEntry(parseVersion, this.units, null, true);
		var special:Null<Array<String>> = null;
		for (name in kept) {
			var fn = units.typed(name);
			if (fn == null)
				return this;
			var origin = fn.origin;
			if (origin == null)
				return this;
			if (fn.physicalOwner != null || fn.originKind == FunctionOriginKind.Specialization
				|| ModuleFunctionEdges.shared(fn) || !units.hasTyped(origin)) {
				if (special == null)
					special = [];
				special.push(name);
			}
		}
		return new PruneEntry(parseVersion, this.units, kept, true, special);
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

	/** Materializes module owners for all kept generated functions not already present in `base` or `extra`. */
	public function keptOwners(base:Map<String, String>, extra:Null<Map<String, String>>):Map<String, String> {
		var result:Map<String, String> = [];
		for (place in 0...names.length) {
			var entry = entries[place];
			var kept = entry == null ? null : entry.kept;
			if (kept == null)
				continue;
			var module = names[place];
			for (name in kept)
				if (base.get(name) != module && (extra == null || extra.get(name) != module))
					result.set(name, module);
		}
		return result;
	}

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

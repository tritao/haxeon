package compiler.compilation;

import compiler.modules.ModuleUnits.UnitVersion;

/** What a module's prune record keeps that a later build need not check one by one (`PruneCertificates`). */
typedef PruneCertificate = {
	/** The record's list of kept functions and the module's units the certificate is of. */
	final kept:Array<String>;

	final units:UnitVersion;

	/** Of `kept`, those a build checks each time: members, specializations and shared helpers, which depend on its program units. */
	final special:Array<String>;
}

/**
 * For each module whose prune a build took from the last one (`FrontendPrunePhase.keepsPrune`), which of the functions it keeps
 * only the functions a build types or invalidates can take out, with an index of the names that can: a build checks the few it
 * typed or invalidated against the index instead of looking up each kept function and its origin among them.
 *
 * A cache of the session, not state: a certificate holds only for the record's very list and the module's very units, and the
 * index may name a module for a name it no longer keeps, which only has the module checked in full. So neither a build that is
 * not taken nor a record a rollback returned to needs it undone.
 */
class PruneCertificates {
	final modules:Map<Int, PruneCertificate> = [];

	/** By a kept function's name or its origin, the modules certified with it. */
	var byName:Map<String, Array<Int>> = [];

	/** The entries of `byName` added, and those of the certificates held. */
	var indexed = 0;

	var held = 0;

	public function new() {}

	public function certificate(module:Int, kept:Array<String>, units:UnitVersion):Null<PruneCertificate> {
		var found = modules.get(module);
		return found != null && found.kept == kept && found.units == units ? found : null;
	}

	/** Certifies `module`, whose units keep the functions of `kept`, each with an origin. */
	public function certify(module:Int, kept:Array<String>, units:compiler.modules.ModuleUnits):Void {
		// Certificates of lists no record holds any more leave names behind: drop them all once they are most of the index.
		if (indexed > 1024 && indexed > held * 4) {
			modules.clear();
			byName = [];
			indexed = 0;
			held = 0;
		}
		var special:Array<String> = [];
		for (name in kept) {
			var fn = units.typed(name);
			if (fn == null)
				return;
			var origin = fn.origin;
			if (origin == null)
				return;
			index(name, module);
			index(origin, module);
			if (fn.physicalOwner != null || fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization
				|| ModuleFunctionEdges.shared(fn))
				special.push(name);
		}
		var previous = modules.get(module);
		if (previous != null)
			held -= previous.kept.length * 2;
		held += kept.length * 2;
		modules.set(module, {kept: kept, units: units.versionStamp(), special: special});
	}

	function index(name:String, module:Int):Void {
		var known = byName.get(name);
		if (known == null)
			byName.set(name, [module]);
		else if (known[known.length - 1] != module)
			known.push(module);
		else
			return;
		indexed++;
	}

	/** Adds to `affected` the modules certified with `name`. */
	public function affectedBy(name:String, affected:Map<Int, Bool>):Void {
		var known = byName.get(name);
		if (known != null)
			for (module in known)
				affected.set(module, true);
	}
}

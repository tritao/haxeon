using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.ir.analysis.IrEntryPrune;
import compiler.ir.reuse.IrLiveness;

/**
 * Each walk the prune reads publishes one liveness value per function (`IrLiveness`): reached, a declaration only, or unreached. A
 * warm build after an edit of a reached body that changes what the body calls but not what is reached walks again and changes the
 * liveness of no function, so the prune and the dispatch walk's unreached set are last build's objects; one after an edit that
 * leaves the body's edges walks nothing again; and one after an edit that makes functions live or dead changes the liveness of
 * those functions and of no other. Each warm module is a fresh build's, as it is and checking its reuse.
 */
class ReachabilityWarmEditMain {
	static final usedSource = "class Used { public static function one():Int return 1; "
		+ "public static function two():Int return 2; public static function three():Int return 3; }";
	static final spareSource = "class Spare { public static function run():Int return helper() + 1; "
		+ "static function helper():Int return 4; }";
	static final mainSource = "class Main { static function main():Int return Used.one() + Used.two(); }";

	static function initialSources():Map<String, String>
		return ["Used.hx" => usedSource, "Spare.hx" => spareSource, "Main.hx" => mainSource];

	static function main():Void {
		var failures:Array<String> = [];
		edit(failures, "a reached body that calls another reached function", files -> files.set("Used.hx",
			StringTools.replace(usedSource, "one():Int return 1;", "one():Int return two() - 1;")), Walked, []);
		edit(failures, "a reached body whose calls stay the same", files -> files.set("Used.hx",
			StringTools.replace(usedSource, "one():Int return 1;", "one():Int return 5;")), Held, []);
		edit(failures, "a call that makes a function and its callee live", files -> files.set("Main.hx",
			StringTools.replace(mainSource, "Used.two();", "Used.two() + Spare.run();")), Walked,
			["Spare.run", "Spare.helper"]);
		edit(failures, "a call removed that makes one function dead", files -> files.set("Main.hx",
			StringTools.replace(mainSource, " + Used.two()", "")), Walked, ["Used.two"]);
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a warm build changes the liveness of exactly the functions whose reach an edit changed");
	}

	/**
	 * Builds the sources, applies `change` and builds again in the same session: each walk the prune reads is `walk` again, and the
	 * liveness of exactly the functions of `flipped` changes. When none changes, the prune's result and the unreached set are last
	 * build's objects. Then the same checking its reuse, where every walk publishes again and the caches are not kept.
	 */
	static function edit(failures:Array<String>, label:String, change:Map<String, String>->Void, walk:WalkExpected,
			flipped:Array<String>):Void {
		for (check in [false, true])
			try {
				var files = initialSources(), session = newCompiler(files, check);
				session.compile("Main");
				var memos = session.sessionScope.stageMemos,
					pruned = memos.entryPruneCache,
					unreached = memos.dispatchWalkCache;
				change(files);
				for (path => text in files)
					session.update(path, text);
				session.addSourceRoot("stdlib");
				var before = session.state.queries.revision,
					warm = session.compile("Main"),
					fresh = newCompiler(files, false).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				for (key in [IrEntryPrune.DISPATCH_LIVENESS, IrEntryPrune.PRUNE_LIVENESS]) {
					var liveness = memos.liveness(key), where = key.name();
					if (!check && liveness.put != (walk == Walked))
						throw '$where: the walk was ${liveness.put ? "walked again" : "held"}';
					var changed = liveness.changed.copy(), expected = flipped.copy();
					changed.sort(Reflect.compare);
					expected.sort(Reflect.compare);
					if (changed.join(",") != expected.join(","))
						throw '$where: the liveness of [${changed.join(", ")}] changed, not of [${expected.join(", ")}]';
					for (name in flipped)
						if (liveness.changedAt(name) <= before)
							throw '$where: the liveness of $name did not change in the database';
					for (name in ["Main.main", "Used.one"])
						if (liveness.changedAt(name) > before)
							throw '$where: the liveness of $name changed in the database';
					if (liveness.stateOf("Used.one") != Reached)
						throw '$where: Used.one is not reached';
				}
				if (!check && flipped.length == 0) {
					var prunedNow = memos.entryPruneCache, unreachedNow = memos.dispatchWalkCache;
					if (pruned == null || prunedNow == null || prunedNow.result != pruned.result)
						throw "the prune ran again, though no function's liveness changed";
					if (unreached == null || unreachedNow == null || unreachedNow.unreached != unreached.unreached)
						throw "the unreached set was made again, though no function's liveness changed";
				}
			} catch (error:Dynamic) {
				failures.push(label + (check ? ", checked" : "") + ": " + Std.string(error));
			}
	}

	/** Inlining is off, so the program's functions are the sources' and each call stays a call. */
	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new CompileOptions({inlining: false, checkReuse: check});
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}
}

/** Whether a warm build walks again (the walk's reads changed) or holds the walk. */
enum WalkExpected {
	Walked;
	Held;
}

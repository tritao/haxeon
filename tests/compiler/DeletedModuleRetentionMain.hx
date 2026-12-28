import compiler.CompileOptions;
import compiler.Compiler;

/**
 * A session that adds modules and deletes them again keeps none of what it made of them: their units' records, IR facts, functions
 * and type descriptors go with the build that takes the deletion (`SessionState.forgetRemovedModules`), and what stays compiles
 * as before (`--check-reuse`). A session that publishes keeps the descriptors, whose identities a running program holds.
 */
class DeletedModuleRetentionMain {
	static final without = "class Main { public static function main():Int return 1; }";

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({checkReuse: true});
		var kept = -1;
		for (round in 0...4) {
			cycle(compiler, round);
			var name = 'Extra$round', state = compiler.state, facts = state.declarationFacts;
			expect(compiler.types.get(name) == null, 'the descriptor of $name');
			for (id in facts.unitCandidates(name)) {
				var record = facts.unitRecord(id);
				expect(record == null || record.module != name, 'the record of ${facts.name(id)}');
			}
			var scope = @:privateAccess state.sessionScope;
			scope.stageMemos.releaseScratch();
			for (fn in @:privateAccess scope.stageMemos.functions.byKey)
				expect(fn == null || !StringTools.startsWith(fn.name, name), 'the function ${fn?.name}');
			var facts = scope.unitIrFacts.memoryUsage().liveEntries + scope.demandEdges.memoryUsage().liveEntries;
			// The first round makes what the program needs of the standard library.
			if (round > 0)
				expect(facts == kept, '${facts - kept} more IR facts');
			kept = facts;
		}
		// The same name again is a module as any other.
		cycle(compiler, 0);

		var live = new Compiler("stdlib");
		live.enablePublicationTracking();
		cycle(live, 0);
		if (live.types.get("Extra0") == null)
			throw "a session that publishes let go of a deleted type's identity";
		Sys.println("PASS: a session keeps nothing it made of a deleted module");
	}

	/** Builds the program with a module of its own number added, and again without it. */
	static function cycle(compiler:Compiler, number:Int):Void {
		compiler.update('Extra$number.hx',
			'class Extra$number { var held:Int; public function new(held:Int) this.held = held;'
			+ ' public function sum(depth:Int):Int return depth <= 0 ? 0 : held + sum(depth - 1); }');
		compiler.update("Main.hx",
			'class Main { public static function main():Int return new Extra$number(${number + 3}).sum(9); }');
		var added = build(compiler);
		if ([for (fn in added.ir.functions) if (StringTools.startsWith(fn.name, 'Extra$number.')) fn].length == 0)
			throw 'the build with Extra$number compiles none of it: '
				+ [for (fn in added.ir.functions) fn.name].slice(0, 20).join(" ");
		compiler.remove('Extra$number.hx');
		compiler.update("Main.hx", without);
		build(compiler);
	}

	/** Builds the program, and takes the build as published where the session publishes. */
	static function build(compiler:Compiler):CompileResult {
		var result = compiler.compile("Main");
		if (compiler.publicationStatus().tracking)
			compiler.acknowledgePublication(result.revision);
		return result;
	}

	static function expect(gone:Bool, what:String):Void
		if (!gone)
			throw 'a session keeps $what after its module was deleted';
}

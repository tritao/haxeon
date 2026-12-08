import compiler.Compiler;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.ir.tools.IrInterpreter;
import compiler.query.QueryStore.StoredQueries;

/**
 * A session restarted from its query store keeps what typing made of each module (`StoredModules`, ADR 0025 F3 c): a restart of an
 * unchanged program types no function, and builds the bytes and warnings the session it restarted from built, for programs that
 * make the generated declarations retention keeps (key path caches, enum interface adapters, generic and enum specializations) and
 * closures; and it leaves the store's modules and facts as they are. An edit after a restart types what the edit reaches, as the live session
 * would, and builds what a fresh compiler builds from the edited sources; so does a restart from a store of two segments.
 */
class StoredModulesRestartMain {
	static inline final IDENTITY = "stored modules test";

	static final PROGRAMS = [
		"key-paths.hx",
		"key-path-observable.hx",
		"enum-interface-conformance.hx",
		"closure-signature-adapters.hx",
		"enum-generic-owner.hx",
		"bounded-generic.hx"
	];

	static final LIB = "class Lib { public static function value() return 1; "
		+ "public static function twice(x:Int):Int return x * 2; }";

	static final MAIN = "class Box<T> { public var item:T; public function new(item:T) this.item = item; } "
		+ "class Node { public var size:Int; public function new(size:Int) this.size = size; } "
		+ "function main():Int { var counts = new Map<String, Int>(); var missing:Int = counts.get(\"none\"); "
		+ "var box = new Box<Int>(Lib.twice(Lib.value())); var path:KeyPath<Node, Int> = \\Node.size; "
		+ "var add = (x:Int) -> x + box.item; return add(path.get(new Node(3))) + missing; }";

	static function main():Void {
		for (program in PROGRAMS)
			restartsAsBuilt(program, sys.io.File.getContent("tests/programs/" + program));
		editsAfterRestart();
		Sys.println("PASS: a restarted session keeps the modules its store holds, and builds what a fresh compiler builds");
	}

	static function restartsAsBuilt(name:String, text:String):Void {
		var first = new Compiler("stdlib");
		first.update("Main.hx", text);
		var built = first.compile("Main");
		var restarted = loaded([save(first, true)]);
		restarted.update("Main.hx", text);
		var rebuilt = restarted.compile("Main");
		expect(rebuilt.metrics.retypedFunctions == 0,
			'$name: the restarted build typed ${rebuilt.metrics.retypedFunctions} functions again');
		expect(restoredModules(rebuilt) > 0, '$name: the restarted build restored no module');
		expect(sameBytes(built, rebuilt), '$name: the restarted build wrote other bytes');
		expect(warnings(first, built) == warnings(restarted, rebuilt), '$name: the restarted build warned otherwise');
		// The modules, declarations and facts the restarted build restored and verified are what the store holds: the next segment
		// writes none of them again. A helper unit's record names the unit that first asked for it, which the order a restart
		// requests owners in can change, so a program with a generic owner's alias writes its module again.
		restarted.state.storedModules.capture(restarted.state);
		var changed = restarted.state.queries.changedKinds(),
			kept = name == "enum-generic-owner.hx" ? ["fact"] : ["module-units", "fact"];
		for (kind in kept)
			expect(!changed.contains(kind), '$name: the restarted build left $kind to write again');
	}

	static function editsAfterRestart():Void {
		var sources = ["Lib.hx" => LIB, "Main.hx" => MAIN];
		var first = compiler(sources);
		var built = first.compile("Main");
		expect(run(built) == 5, "the first build runs");
		expect(warnings(first, built).length > 0, "the first build warns");
		var whole = save(first, true);

		// The body of a function whose result is inferred: its callers are typed again, as in the live session.
		var restarted = loaded([whole]);
		update(restarted, sources);
		sources.set("Lib.hx", StringTools.replace(LIB, "return 1", "return 2"));
		update(restarted, sources);
		var edited = restarted.compile("Main");
		expect(run(edited) == 7, "the edit after a restart runs");
		expect(restoredModules(edited) > 0, "the edited build after a restart restored no module");
		expect(edited.metrics.retypedFunctions > 0, "the edit after a restart typed nothing again");
		matchesFresh(restarted, edited, sources, "the body edit after a restart");

		// A signature edit in the same session, then a restart from the whole store and the segment the edits wrote.
		sources.set("Lib.hx", StringTools.replace(sources.get("Lib.hx") ?? "", "twice(x:Int):Int return x * 2",
			"twice(x:Int):Int return x * 3"));
		update(restarted, sources);
		var again = restarted.compile("Main");
		expect(run(again) == 9, "the second edit runs");
		matchesFresh(restarted, again, sources, "the second edit");
		var segment = save(restarted, false);
		var twice = loaded([whole, segment]);
		update(twice, sources);
		var rebuilt = twice.compile("Main");
		expect(rebuilt.metrics.retypedFunctions == 0,
			'the restart from two segments typed ${rebuilt.metrics.retypedFunctions} functions again');
		matchesFresh(twice, rebuilt, sources, "the restart from two segments");
	}

	static function matchesFresh(session:Compiler, result:compiler.Compiler.CompileResult, sources:Map<String, String>,
			what:String):Void {
		var fresh = compiler(sources), expected = fresh.compile("Main");
		expect(sameBytes(expected, result), '$what wrote other bytes than a fresh build');
		expect(warnings(fresh, expected) == warnings(session, result), '$what warned otherwise than a fresh build');
	}

	static function save(target:Compiler, whole:Bool):haxe.io.Bytes {
		target.state.storedModules.capture(target.state);
		return target.state.queries.save(IDENTITY, whole).bytes();
	}

	static function loaded(segments:Array<haxe.io.Bytes>):Compiler {
		// The tables numbered otherwise than the writer's (`CompileOptions.shiftStoreIds`): an id the store leaks fails.
		var result = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, segments, true));
		expect(result.storeLoaded, "the store loads");
		return result;
	}

	static function compiler(sources:Map<String, String>):Compiler {
		var result = new Compiler("stdlib");
		update(result, sources);
		return result;
	}

	static function update(target:Compiler, sources:Map<String, String>):Void
		for (path => text in sources)
			target.update(path, text);

	static function restoredModules(result:compiler.Compiler.CompileResult):Int {
		var report = result.metrics.storedModulesRestored;
		return report == null ? 0 : Std.parseInt(report.split(" ")[0]) ?? 0;
	}

	static function sameBytes(left:compiler.Compiler.CompileResult, right:compiler.Compiler.CompileResult):Bool {
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(left.artifact))
			.equals(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(right.artifact)));
	}

	static function warnings(target:Compiler, result:compiler.Compiler.CompileResult):String
		return [for (warning in target.warnings(result.moduleNames)) warning.format()].join("\n");

	static function run(result:compiler.Compiler.CompileResult):Int
		return new IrInterpreter(result.ir).run("main");

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}

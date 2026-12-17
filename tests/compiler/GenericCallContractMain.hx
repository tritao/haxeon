import compiler.CompileOptions;
import compiler.Compiler;
import compiler.query.QueryStore.StoredQueries;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/** Ordinary calls observe the specialization's contract. The inliner still observes its implementation. */
class GenericCallContractMain {
	static inline final STORE = "generic call contract";
	static final CALLERS = ["Left.run", "Right.run"];

	static function main():Void {
		iterationAlias();
		multipleReads();
		for (inlining in [false, true])
			exercise(inlining);
		Sys.println("PASS: generic implementation edits preserve ordinary callers and update emitted code");
	}

	/** Storing an iterable in an inferred local requires the erased protocol at the call site. */
	static function iterationAlias():Void {
		var c = new Compiler("stdlib");
		c.livePatching = false;
		c.options = new CompileOptions({checkReuse: true});
		c.update("Main.hx", "function main():Int return Lib.total([1, 2], v -> v);");
		function update(alias:Bool):Void {
			var local = alias ? "var items = values;" : "", source = alias ? "items" : "values";
			c.update("Lib.hx", "class Lib { public static function total<T>(values:Iterable<T>, weight:T->Int):Int {"
				+ '$local var sum = 0; for (v in $source) sum += weight(v); return sum; } }');
			var built = c.compile("Main");
			if (!built.retyped.contains("Main.main") || GeneratedProgramRunner.exitCode(built) != 3)
				throw 'iteration representation changed without refreshing main: ${built.retyped}';
		}
		update(false);
		update(true);
		update(false);
	}

	/** All changed reads must qualify, even when the first one can be replayed independently. */
	static function multipleReads():Void {
		var c = new Compiler("stdlib");
		c.livePatching = false;
		c.options = new CompileOptions({checkReuse: true});
		c.update("Main.hx", "function main():Int return Lib.first(1, 2) + Lib.second(10, 20);");
		function update(result:String, extra:String, expected:Int, retype:Bool):Void {
			c.update("Lib.hx", 'class Lib { public static function first<T>(a:T,b:T):T return $result;'
				+ ' public static function second<T>(a:T,b:T$extra):T return $result; }');
			var built = c.compile("Main");
			if (built.retyped.contains("Main.main") != retype || GeneratedProgramRunner.exitCode(built) != expected)
				throw 'incorrect invalidation for two generic calls: ${built.retyped}';
		}
		update("a", "", 11, true);
		update("b", "", 22, false);
		update("a", ", ?extra:Int", 11, true);
		update("b", ", ?extra:Int", 22, false);
	}

	static function exercise(inlining:Bool):Void {
		function ops(flag:Bool):String
			return "class Ops { public static function left():Bool return true;"
				+ ' public static function right(flag:Bool = $flag):Bool return flag; }';
		var files = [
			"Ops.hx" => ops(true),
			"Left.hx" => "class Left { public static function run():Int return Lib.pick(1, 10); }",
			"Right.hx" => "class Right { public static function run():Int return Lib.pick(2, 20); }",
			"Main.hx" => "function main():Int return Left.run() + Right.run();"
		];
		function setup(?store:StoredQueries):Compiler {
			var c = new Compiler("stdlib", null, null, store);
			c.livePatching = false;
			c.options = new CompileOptions({inlining: inlining, checkReuse: true});
			if (store != null && !c.storeLoaded)
				throw "contract store did not load";
			for (path => text in files)
				c.update(path, text);
			return c;
		}
		function library(body:String, ?extra:String):String
			return 'class Lib { public static function pick<T>(a:T, b:T${extra ?? ""}):T $body }';
		files.set("Lib.hx", library("return a;"));
		var c = setup();
		if (GeneratedProgramRunner.exitCode(c.compile("Main")) != 3)
			throw "bad cold result";
		function edit(label:String, source:String, exit:Int, retype:Bool):Void {
			files.set("Lib.hx", source);
			c.update("Lib.hx", source);
			var built = c.compile("Main"), fresh = setup().compile("Main");
			if (GeneratedProgramRunner.exitCode(built) != exit || built.artifact.hashLink().hashLinkBytes().flatten()
				.compare(fresh.artifact.hashLink().hashLinkBytes().flatten()) != 0)
				throw '$label (inlining=$inlining): emitted code differs from fresh or returned the wrong value';
			for (name in CALLERS)
				if (built.retyped.contains(name) != retype)
					throw '$label (inlining=$inlining): expected retype=$retype for $name, got ${built.retyped}';
		}
		edit("body", library("return b;"), 30, false);
		function restart():Void {
			c.state.storedModules.capture(c.state);
			var saved = c.state.queries.save(STORE, true).bytes();
			c = setup(new StoredQueries(STORE, [saved], true));
		}
		restart();
		edit("body after restart", library("return a;"), 3, false);
		edit("read left", library("return Ops.left() ? a : b;"), 3, false);
		edit("switch read", library("return Ops.right() ? a : b;"), 3, false);
		restart();
		files.set("Ops.hx", ops(false));
		c.update("Ops.hx", ops(false));
		var changed = c.compile("Main");
		if (GeneratedProgramRunner.exitCode(changed) != 30)
			throw 'specialization lost its new default argument dependency after restart (inlining=$inlining)';
		edit("parameter write", library("{ a = b; return a; }"), 30, true);
		edit("remove write", library("return a;"), 3, true);
		edit("written type", library("{ var result:T = b; return result; }"), 30, true);
		edit("remove type", library("return a;"), 3, true);
		edit("signature", library("return b;", ", ?extra:Int"), 30, true);
	}
}

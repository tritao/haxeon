import compiler.Compiler;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;

/**
 * Without a semantic index to rebuild (command-line builds), editing one module must not retype or regenerate the
 * functions of a module whose source did not change, even though one of them calls into the edited module.
 */
class IncrementalSnapshotMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Util.hx",
			"function one():Int { return 1; } function two():Int { return one() + 1; } function unused():Int { return 9; }");
		compiler.update("Main.hx",
			"function helper():Int { return 5; } function other():Int { return helper() + 1; } "
			+ "function main():Int { return Util.two() + other(); }");
		compiler.compile("Main", null, false);

		// Util.two gains an optional parameter, so its caller Main.main is invalidated and Main's module snapshot would be
		// refreshed. Main.helper and Main.other did not change and must be left alone.
		compiler.update("Util.hx",
			"function one():Int { return 10; } function two(extra:Int = 0):Int { return one() + 1 + extra; } function unused():Int { return 9; }");
		var changed = compiler.compile("Main", null, false);
		var regenerated = changed.regenerated;
		if (regenerated.indexOf("Util.two") < 0 || regenerated.indexOf("Main.main") < 0)
			throw 'The edited function or its caller was not regenerated: $regenerated';
		for (untouched in ["Main.helper", "Main.other"])
			if (regenerated.indexOf(untouched) >= 0)
				throw '$untouched is in a module whose source did not change and was regenerated: $regenerated';

		// The same edit with an index to maintain refreshes the whole module snapshot, which regenerates the IR of every function
		// of the module. A function whose regenerated IR equals the published one is not reported, so it is not lowered or patched.
		var indexed = new Compiler("stdlib");
		indexed.update("Util.hx",
			"function one():Int { return 1; } function two():Int { return one() + 1; } function unused():Int { return 9; }");
		indexed.update("Main.hx",
			"function helper():Int { return 5; } function other():Int { return helper() + 1; } "
			+ "function main():Int { return Util.two() + other(); }");
		indexed.compile("Main");
		indexed.update("Util.hx",
			"function one():Int { return 10; } function two(extra:Int = 0):Int { return one() + 1 + extra; } function unused():Int { return 9; }");
		var indexedResult = indexed.compile("Main");
		if (indexedResult.regenerated.indexOf("Main.main") < 0 || indexedResult.regenerated.indexOf("Util.two") < 0)
			throw 'An indexed compile should still report the edited function and its caller: ${indexedResult.regenerated}';
		if (indexedResult.regenerated.indexOf("Main.helper") >= 0)
			throw 'A function whose regenerated IR is unchanged should not be reported: ${indexedResult.regenerated}';

		// A syntactic lambda name has no capture suffix. When captures change, it must not keep a previous body
		// alive alongside the newly typed closure, even if that old body now calls a constructor with another ABI.
		for (withIndex in [false, true]) {
			var closures = new Compiler("stdlib");
			var first = "class Main { public function new() {} public function run():Int { "
				+ "var f = function() return new Counter(); return f().value; } "
				+ "public static function main():Int return new Main().run(); } "
				+ "private class Counter { public final value:Int; public function new() value = 1; }";
			var captured = "class Main { public function new() {} public function run():Int { "
				+ "var f = function() return new Counter(this); return f().value; } "
				+ "public static function main():Int return new Main().run(); } "
				+ "private class Counter { public final value:Int; public function new(owner:Main) value = 2; }";
			closures.update("Main.hx", first);
			var initial = closures.compile("Main", null, withIndex);
			IrVerifier.verify(initial.ir);
			closures.update("Main.hx", captured);
			var changedCapture = closures.compile("Main", null, withIndex);
			IrVerifier.verify(changedCapture.ir);
			if (new IrInterpreter(changedCapture.ir).run("Main.main") != 2)
				throw "A changed capture retained an obsolete closure";
			closures.update("Main.hx", first);
			var restoredCapture = closures.compile("Main", null, withIndex);
			IrVerifier.verify(restoredCapture.ir);
			if (new IrInterpreter(restoredCapture.ir).run("Main.main") != 1)
				throw "Removing a capture retained an obsolete closure";
		}
		Sys.println("PASS: unindexed incremental builds skip snapshot refreshes of unchanged modules");
	}
}

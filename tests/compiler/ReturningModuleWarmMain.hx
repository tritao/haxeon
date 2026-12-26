import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;

/**
 * A module whose file is removed and comes back is a new state of the module, whose text was never compiled: a warm build parses
 * and types the text that came back, and keeps nothing made from the text that left, whose source the session let go of
 * (`ModuleState.revision`). Here the module comes back with the text it had and with another, never edited in between.
 */
class ReturningModuleWarmMain {
	static final box = "class Box { public function new() {} public function value():Int return 1; }";
	/** Module-level functions only: the file declares no type, so its going and coming back leaves every other module's names as they were. */
	static final first = "function run():Int { var box = new Box(); return box.value() + first(); }\n"
		+ "@:keep function first():Int return 1;\n";
	static final second = "function run():Int { var box = new Box(); return box.value() + second(); }\n"
		+ "@:keep function second():Int return 2;\n";
	static final withT = "class Main { public static function main():Int return T.run() + new Box().value(); }";
	static final withoutT = "class Main { public static function main():Int return new Box().value(); }";

	static function functionNames(result:compiler.Compiler.CompileResult):Array<String>
		return [for (fn in result.ir.functions) if (StringTools.startsWith(fn.name, "T.")) fn.name];

	static function expect(result:compiler.Compiler.CompileResult, has:String, lacks:String, what:String):Void {
		var names = functionNames(result);
		if (names.indexOf(has) < 0 || names.indexOf(lacks) >= 0)
			throw '$what: T compiles to ${names.join(", ")}, not $has';
	}

	static function main():Void {
		for (mode in [Strict, Off]) {
			for (back in [first, second]) {
				var compiler = new Compiler("stdlib");
				// Null safety reads the text of a method call's receiver (`NullSafety.memberSpan`).
				compiler.options = new CompileOptions({nullSafety: [new NullSafetyRule("", mode)]});
				compiler.update("Box.hx", box);
				compiler.update("T.hx", first);
				compiler.update("Main.hx", withT);
				expect(compiler.compile("Main"), "T.first", "T.second", "the first build");
				for (round in 0...2) {
					compiler.remove("T.hx");
					compiler.update("Main.hx", withoutT);
					var removed = functionNames(compiler.compile("Main"));
					if (removed.length != 0)
						throw 'the build without T.hx compiles ${removed.join(", ")}';
					compiler.update("T.hx", back);
					compiler.update("Main.hx", withT);
					var returned = try compiler.compile("Main") catch (error:Dynamic)
						throw 'T.hx came back ($round): $error';
					if (back == first)
						expect(returned, "T.first", "T.second", 'T.hx came back as it was ($round)');
					else
						expect(returned, "T.second", "T.first", 'T.hx came back with other text ($round)');
					back = first;
				}
			}
		}
		Sys.println("PASS: a module whose file comes back is compiled from the text that came back");
	}
}

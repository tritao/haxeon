import compiler.Compiler;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.service.LanguageService;

/**
 * W1001: a nullable number read as a plain one warns, since null silently becomes the default. Warnings are kept with the
 * body that raised them, so an incremental compile that reuses the body keeps them and one that deletes it drops them.
 */
class TypingWarningsMain {
	static final quiet = "function other():Int { return 1; }";

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source("var m = [\"a\" => 40]; return m.get(\"a\") + other();", quiet));
		var warnings = compile(compiler);
		if (warnings.length != 1 || warnings[0].code != "W1001" || !warnings[0].severity.match(Warning))
			throw 'expected one W1001 warning, got ${describe(warnings)}';
		var fix = warnings[0].fixes.length == 1 ? warnings[0].fixes[0] : null;
		if (fix == null || fix.edits.length != 1 || fix.edits[0].replacement != '(m.get("a") ?? 0)')
			throw 'W1001 should offer to write the default out, got ${fix == null ? "no fix" : fix.edits[0].replacement}';

		// Another function's body changes; the warned one is reused, not typed again, and keeps its warning.
		compiler.update("Main.hx",
			source("var m = [\"a\" => 40]; return m.get(\"a\") + other();", "function other():Int { return 2; }"));
		var reuse = compiler.compile("Main");
		if (reuse.retyped.indexOf("main") >= 0)
			throw 'main was typed again, so this does not test reuse: ${reuse.retyped}';
		warnings = compiler.warnings(reuse.moduleNames);
		if (warnings.length != 1)
			throw 'a reused body lost its warning: ${describe(warnings)}';

		// Writing the default out is what the warning asks for, and silences it.
		compiler.update("Main.hx", source("var m = [\"a\" => 40]; return (m.get(\"a\") ?? 0) + other();", quiet));
		warnings = compile(compiler);
		if (warnings.length != 0)
			throw 'an explicit default still warned: ${describe(warnings)}';

		// Explicit checks and joins that keep the null do not warn.
		compiler.update("Main.hx",
			source("var xs = [1]; var top = xs.pop(); if (top == null) return 0; var kept = true ? xs.pop() : 5; return top + other() + (kept == null ? 0 : 1);",
			quiet));
		warnings = compile(compiler);
		if (warnings.length != 0)
			throw 'checked values warned: ${describe(warnings)}';

		// A warned function that is deleted takes its warning with it.
		compiler.update("Main.hx",
			"@:nullSafety(Off) function helper():Int { var m = [\"a\" => 1]; return m.get(\"a\"); } function main():Int return helper();");
		if (compile(compiler).length != 1)
			throw "the helper's warning was not reported";
		compiler.update("Main.hx", "function main():Int return 42;");
		warnings = compile(compiler);
		if (warnings.length != 0)
			throw 'a deleted function kept its warning: ${describe(warnings)}';

		// A class's copy of an interface default warns in the interface's file. An edit that does not type the copy again keeps the
		// warning; one that takes the copy from the class drops it.
		var defaults = new Compiler("stdlib");
		defaults.update("Measured.hx",
			'@:nullSafety(Off) interface Measured { function size():Int; function twice():Int { var m = ["a" => size()]; return m.get("a") * 2; } }');
		defaults.update("Other.hx", "class Other { public static function value():Int return 1; }");
		defaults.update("Main.hx", ruler(true, "return new Ruler().twice() + Other.value();"));
		if (compile(defaults).length != 1)
			throw 'the copy of a default did not warn: ${describe(compile(defaults))}';
		defaults.update("Other.hx", "class Other { public static function value():Int return 2; }");
		warnings = compile(defaults);
		if (warnings.length != 1)
			throw 'an edit elsewhere lost the warning of a default\'s copy: ${describe(warnings)}';
		defaults.update("Main.hx", ruler(false, "return new Ruler().size() + Other.value();"));
		warnings = compile(defaults);
		if (warnings.length != 0)
			throw 'a class without the copy kept its warning: ${describe(warnings)}';

		// The language service publishes the same warnings with the document's diagnostics.
		var service = new LanguageService("stdlib");
		service.update("Main.hx", source("var m = [\"a\" => 40]; return m.get(\"a\") + other();", quiet));
		service.analyze("Main");
		var published = [
			for (diagnostic in service.diagnostics("Main.hx"))
				if (diagnostic.code == "W1001") diagnostic
		];
		if (published.length != 1 || !published[0].severity.match(Warning))
			throw 'the language service did not publish the warning: ${describe(service.diagnostics("Main.hx"))}';
		warningsKeepFastPaths();
		Sys.println("PASS: typing warnings survive reuse, leave with their body or a default's copy, and reach the language service");
	}

	/**
	 * A warning in one module leaves a check of an unedited program, and of a body edit in another module, on their fast paths,
	 * which type nothing of the rest again (`AnalysisTransaction.tryFastAnalysis`), and is reported each time. An error does not:
	 * the module that has it is analyzed until it is gone. Main counts its calls: a body edit of a pure function types its callers
	 * again.
	 */
	static function warningsKeepFastPaths():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Warned.hx",
			'@:nullSafety(Off) class Warned { public static function read():Int { var m = ["a" => 40]; return m.get("a"); } }');
		compiler.update("Main.hx", "var calls = 0; function main():Int { calls++; return Warned.read() + 1; }");
		var expected = checkWarnings(compiler);
		if (expected.length != 1 || expected[0].code != "W1001")
			throw 'expected one W1001 warning of a check, got ${describe(expected)}';
		var semantic = compiler.state.semanticProgram;
		function expectFast(edit:String):Void {
			var warnings = checkWarnings(compiler);
			if (compiler.state.semanticProgram != semantic)
				throw '$edit analyzed the program again because an unedited module has a warning';
			if (describe(warnings) != describe(expected))
				throw '$edit reported other warnings: ${describe(warnings)}';
		}
		expectFast("a check without an edit");
		compiler.update("Main.hx", "var calls = 0; function main():Int { calls++; return Warned.read() + 2; }");
		expectFast("a check of a body edit");
		compiler.update("Main.hx", 'var calls = 0; function main():Int { calls++; return "no"; }');
		var failed = try {
			checkWarnings(compiler);
			false;
		} catch (_:CompileError) true;
		if (!failed)
			throw "a check of a body with a type error passed";
		failed = try {
			checkWarnings(compiler);
			false;
		} catch (_:CompileError) true;
		if (!failed)
			throw "a check without an edit forgot the error of the last one";
	}

	/** The warnings a check of the program reports, as `haxeon check` makes one (`CompilerDriver.checkWithSession`). */
	static function checkWarnings(compiler:Compiler):Array<Diagnostic>
		return compiler.warnings(compiler.analyze("Main", null, {
			requireEntry: true,
			roots: [],
			indexSemantics: false,
			fastCheck: true
		}).moduleNames);

	static function ruler(implementsMeasured:Bool, mainBody:String):String
		return 'class Ruler${implementsMeasured ? " implements Measured" : ""} { public function new() {} public function size():Int return 10; }'
			+ ' function main():Int { $mainBody }';

	static function source(mainBody:String, rest:String):String
		return '@:nullSafety(Off) function main():Int { $mainBody } $rest';

	static function compile(compiler:Compiler):Array<Diagnostic>
		return compiler.warnings(compiler.compile("Main").moduleNames);

	static function describe(diagnostics:Array<Diagnostic>):String
		return '[' + [for (diagnostic in diagnostics) diagnostic.format()].join("; ") + ']';
}

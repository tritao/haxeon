import compiler.CompileOptions;
import compiler.Compiler;
import compiler.WarningRule;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.runtime.CompilerIntrinsics;
import compiler.service.LanguageService;

/**
 * Warning rules (`CompileOptions.warnings`) set each warning's level per module path, the last matching rule deciding; `off`
 * leaves a warning out, `error` fails the compile with it. `@:noWarning` on a declaration silences warnings inside it. The rules
 * apply when warnings are reported, so they are no part of a compile's key and changing them builds nothing again.
 */
class WarningRulesMain {
	static function main():Void {
		testRules();
		testOptions();
		testLevels();
		testMetadata();
		Sys.println("PASS: warning rules set levels per module, @:noWarning silences a declaration, and neither rebuilds");
	}

	static function testRules():Void {
		for (text in ["unused-local=off", "all=error", "null-default=warn:app.ui"])
			expect(WarningRule.parse(text).argument() == text, 'a rule reads back as written: $text');
		for (bad in ["unused-local", "unused-locals=off", "all=loud", "all=off:a-b", "=off"])
			expect(WarningRule.parse(bad) == null, 'not a rule: $bad');
		var rules = [
			WarningRule.parse("all=error"),
			WarningRule.parse("unused-local=warn"),
			WarningRule.parse("unused-local=off:app.gen")
		];
		expect(WarningRule.levelOf(rules, "app.Main", DiagnosticCode.UNUSED_LOCAL) == Warn, "a named rule refines all");
		expect(WarningRule.levelOf(rules, "app.Main", DiagnosticCode.NULL_DEFAULT) == Error,
			"all reaches the other warnings");
		expect(WarningRule.levelOf(rules, "app.gen.Parser", DiagnosticCode.UNUSED_LOCAL) == Off,
			"a path rule reaches the modules below it");
		expect(WarningRule.levelOf(rules, "app.generated.Parser", DiagnosticCode.UNUSED_LOCAL) == Warn,
			"a path is matched by whole segments");
		expect(WarningRule.levelOf([], "app.Main", DiagnosticCode.UNUSED_LOCAL) == Warn,
			"every warning warns by default");
	}

	static function testOptions():Void {
		var options = CompileOptions.fromArguments(["--warning=all=error", "--warning=unused-local=off:app"]);
		expect([for (rule in options.warnings) rule.argument()].join(" ") == "all=error unused-local=off:app",
			"the compiler reads the flags in order");
		expect(options.arguments().indexOf("--warning=all=error") >= 0, "and writes them back");
		expect(options.key() == new CompileOptions().key(), "the rules change no output, so the key leaves them out");
		var message = try {
			CompileOptions.fromArguments(["--warning=loud"]);
			"";
		} catch (error:haxe.Exception) error.message;
		expect(message.indexOf("NAME=LEVEL") >= 0, 'a malformed rule is a usage error: $message');
	}

	static function testLevels():Void {
		var compiler = new Compiler(null, CompilerIntrinsics.configuration());
		compiler.update("Main.hx", "function main():Int { var unused = 1; return 0; }");
		var result = compiler.compile("Main");
		expect(compiler.warnings(result.moduleNames).length == 1, "the unused local warns");
		compiler.options = compiler.options.withWarnings([WarningRule.parse("unused-local=off")]);
		expect(compiler.warnings(result.moduleNames).length == 0, "turned off, it is not reported");
		var again = compiler.compile("Main");
		expect(again.retyped.length == 0, 'changing the rules types nothing again: ${again.retyped}');
		compiler.options = compiler.options.withWarnings([WarningRule.parse("all=error")]);
		var raised = compiler.warnings(result.moduleNames);
		expect(raised.length == 1 && raised[0].severity.match(Error) && raised[0].code == "W1005",
			"raised to an error, it keeps its code: " + describe(raised));
		var reported:Array<Diagnostic> = [], failed:Array<Diagnostic> = [];
		try
			compiler.reportWarnings(result.moduleNames, warnings -> for (warning in warnings)
				reported.push(warning))
		catch (error:compiler.core.Diagnostic.CompileError)
			failed = error.diagnostics;
		expect(reported.length == 0 && failed.length == 1, "an error-level warning fails the compile");
		compiler.options = compiler.options.withWarnings([
			WarningRule.parse("all=error"),
			WarningRule.parse("all=off:Main")
		]);
		expect(compiler.warnings(result.moduleNames).length == 0, "a later rule on the module wins");

		// The language service shows the document's warnings at the same levels.
		var service = new LanguageService();
		service.configure("default", "default", [], null, "", null, null, [WarningRule.parse("unused-local=error")]);
		service.update("Main.hx", "function main():Int { var unused = 1; return 0; }");
		service.analyze("Main");
		var shown = [for (diagnostic in service.diagnostics("Main.hx")) if (diagnostic.code == "W1005") diagnostic];
		expect(shown.length == 1 && shown[0].severity.match(Error),
			"the editor shows it as an error: " + describe(shown));
	}

	static function testMetadata():Void {
		var compiler = new Compiler(null, CompilerIntrinsics.configuration());
		compiler.update("Main.hx", [
			"class Main {",
			"  public static function main():Int { var shown = 1; return Quiet.run() + loud(); }",
			"  @:noWarning(\"unused-local\") static function loud():Int { var hidden = 1; return 0; }",
			"}",
			"@:noWarning class Quiet { public static function run():Int { var alsoHidden = 1; return 0; } }"
		].join("\n"));
		var warnings = compiler.warnings(compiler.compile("Main").moduleNames);
		expect(warnings.length == 1 && warnings[0].message == "Unused local shown",
			"@:noWarning silences its declaration's warnings only: " + describe(warnings));
		compiler.update("Main.hx",
			"class Main { @:noWarning(\"unused-locals\") public static function main():Int return 0; }");
		var message = try {
			compiler.compile("Main");
			"";
		} catch (error:compiler.core.Diagnostic.CompileError) error.diagnostic.format();
		expect(message.indexOf("E1024") >= 0 && message.indexOf("@:noWarning takes warning names") >= 0,
			'a name no warning has is an error: $message');
	}

	static function describe(diagnostics:Array<Diagnostic>):String
		return '[' + [for (diagnostic in diagnostics) diagnostic.format()].join("; ") + ']';

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}

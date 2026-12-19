import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.Diagnostic;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * The null-safety checker (`@:nullSafety`, docs/reference/LANGUAGE_SUPPORT.md, "Null safety") reports what stock Haxe 4.3.7
 * reports, at the same lines and columns: the fixtures are Haxe's own probes, and each expectation below is Haxe's output for
 * them in that mode, but where a comment says how Haxeon differs. Off by default, set per class, field, expression and by rule.
 */
class NullSafetyMain {
	static final FIXTURES = "tests/fixtures/null-safety/";

	static function main():Void {
		var probe = File.getContent(FIXTURES + "Probe.hx");
		// What every mode reports of the probe; it checks before reading `l.length` where Haxe's probe used `?.`.
		var common = [
			"16:10 Cannot use \"this\" until all instance fields are initialized.",
			"20:45 Cannot return nullable value of Null<String> as String",
			"23:3 Cannot assign nullable value here.",
			"24:7 Cannot pass nullable value to not-nullable argument \"s\" of function \"arg\".",
			"32:19 Cannot cast nullable value to not nullable type.",
			"34:15 Cannot pass nullable value to not-nullable argument \"s\" of function \"take\".",
			"37:13 Cannot access \"length\" of a nullable value.",
			"42:3 Cannot assign nullable value here.",
			"44:3 Cannot assign nullable value here.",
			"46:3 Cannot call a nullable value."
		];
		// A closure Strict checks may run later, so it trusts no narrowing of a local it captures.
		var closure = "50:23 Cannot pass nullable value to not-nullable argument \"s\" of function \"arg\".";
		// Legacy `@:nullSafety(Loose)` upgrades to Strict (ADR 0041 Stage 4).
		expectFindings("the probe, Loose (upgraded to Strict)", mode(probe, "Loose"), common.concat([closure]));
		expectFindings("the probe, Strict", mode(probe, "Strict"), common.concat([closure]));
		// StrictThreaded narrows no field that is not final: `if (o.c != null) arg(o.c)` is reported.
		expectFindings("the probe, StrictThreaded", mode(probe, "StrictThreaded"),
			common.concat([
				closure,
				"40:24 Cannot pass nullable value to not-nullable argument \"s\" of function \"arg\"."
			]));

		var narrowing = File.getContent(FIXTURES + "Narrowing.hx");
		// Legacy `@:nullSafety(Loose)` upgrades to Strict: a call forgets field narrowing; StrictThreaded narrows no mutable field at all.
		expectFindings("field narrowing, Loose (upgraded to Strict)", mode(narrowing, "Loose"),
			["9:10 Cannot access \"length\" of a nullable value."]);
		expectFindings("field narrowing, Strict", mode(narrowing, "Strict"),
			["9:10 Cannot access \"length\" of a nullable value."]);
		expectFindings("field narrowing, StrictThreaded", mode(narrowing, "StrictThreaded"),
			["9:10 Cannot access \"length\" of a nullable value.",
			"12:9 Cannot access \"length\" of a nullable value."]);

		expectFindings("fields, constructors and conversions", File.getContent(FIXTURES + "Initialization.hx"), [
			"15:3 Cannot call method helper until all instance fields are initialized.",
			"17:11 Cannot use field b until initialization.",
			"11:2 Field \"neverSet\" is not nullable thus should have an initial value or should be initialized in constructor.",
			"12:2 Field \"opt\" is not nullable thus should have an initial value or should be initialized in constructor.",
			"24:2 Field \"st\" is not nullable thus should have an initial value.",
			"29:3 Cannot assign nullable value here.",
			"30:28 Cannot use nullable value of String as an item in Array<String>",
			"32:3 Cannot unify Array<Null<String>> with Array<String>",
			// Haxe points at the declaration (33:3); Haxeon at the field of the literal that is null.
			"33:26 Cannot assign nullable value here.",
			"36:3 Cannot unify (String)->Void with (Null<String>)->Void",
			"37:3 Cannot assign nullable value here.",
			"39:3 Cannot assign nullable value here.",
			// Haxe points at the declaration (lines 41-44); Haxeon at the switch's branch that is null.
			"42:15 Cannot assign nullable value here.",
			"52:4 Cannot assign nullable value here."
		]);
		expectFindings("generic functions", File.getContent(FIXTURES + "Generics.hx"), []);
		expectFindings("an enum constructor's argument, and an optional one",
			"enum E { A(value:String, ?other:String); }\n"
			+ "@:nullSafety(Strict) class Main { static function main() { var s:Null<String> = null; var e = A(s, s); } }",
			["2:97 Cannot pass nullable value to not-nullable argument \"value\" of function \"A\"."]);

		// Strict by default; explicit Off rules or metadata opt out.
		var unchecked = "class Main { static function main() { var s:String = null; trace(s); } }";
		expectFindings("no metadata, no rule (Strict by default)", unchecked,
			["1:39 Cannot assign nullable value here."]);
		expectFindings("Off rule on the module", unchecked, [], [new NullSafetyRule("Main", Off)]);
		// Off on a field, an expression or a statement.
		expectFindings(
			"Off on a field, an expression and a statement",
			"class Main { @:nullSafety(Off) static function f() { var s:String = null; }\n"
				+ "static function main() { var t:String = @:nullSafety(Off) (null : Null<String>);\n"
				+ "@:nullSafety(Off) var u:String = null; var v:String = null; } }",
			// The Off expression is not checked, but its value is still a Null<String> where the local takes it, as in Haxe.
			["2:26 Cannot assign nullable value here.", "3:40 Cannot assign nullable value here."]
		);
		expectFindings("an argument Haxe does not take", "@:nullSafety(Yes) class Main { static function main() {} }",
			["1:1 Invalid argument for @:nullSafety meta"]);

		// A rule is Haxe's `--macro nullSafety(path, mode, recursive)`, with metadata applied after it.
		expectFindings("a Strict rule after an Off rule", unchecked, ["1:39 Cannot assign nullable value here."],
			[new NullSafetyRule("", Off), new NullSafetyRule("Main", Strict)]);
		expectFindings("an Off rule on another package leaves Main checked", unchecked,
			["1:39 Cannot assign nullable value here."], [new NullSafetyRule("other", Off)]);
		// A module-level function is a static of its module's class, checked by default.
		var moduleLevel = "function main():Void { var s:String = null; }";
		expectFindings("module-level function checked by default", moduleLevel,
			["1:24 Cannot assign nullable value here."]);
		expectFindings("Off rule on a module-level function", moduleLevel, [], [new NullSafetyRule("Main", Off)]);
		expectFindings("metadata on a module-level function under Off rule", "@:nullSafety(Strict) " + moduleLevel,
			["1:45 Cannot assign nullable value here."], [new NullSafetyRule("", Off)]);
		// Any module-level function, the entry's `main` too: it is named after its module (`pack.Mod.f`), as a member of a
		// type of that name would be, whether the module declares one or not.
		var helper = "function helper():Void { var s:String = null; }\n";
		expectFindings("module-level function besides main checked by default",
			helper + "function main():Void helper();",
			["1:26 Cannot assign nullable value here."]);
		expectFindings("module-level function beside its module's class checked by default",
			helper + "class Main { static function main():Void helper(); }",
			["1:26 Cannot assign nullable value here."]);
		expectFindings("Off metadata on a module-level function besides main",
			"@:nullSafety(Off) " + helper + "class Main { static function main():Void helper(); }", []);
		var packaged = ["pack/Util.hx" => "package pack;\n" + helper],
			callsPack = "class Main { static function main():Void pack.Util.helper(); }",
			assigned = "Cannot assign nullable value here.";
		expectFindings("a packaged module's function checked by default", callsPack, ['2:26 $assigned'],
			null, packaged);
		expectFindings("Off rule on a packaged module's function", callsPack, [],
			[new NullSafetyRule("pack", Off)], packaged);
		expectFindings("another package's Off rule leaves packaged module's function checked", callsPack,
			['2:26 $assigned'], [new NullSafetyRule("other", Off)], packaged);
		// A private type is its module's (`Mod.Type` to a rule), though its path holds the module as `_Mod`.
		var privateType = "class Main { static function main():Void Other.f(); }\n"
			+ "private class Other { public static function f():Void { var s:String = null; } }";
		expectFindings("a private type checked by default", privateType, ['2:57 $assigned']);
		expectFindings("its module's Off rule reaches a private type", privateType, [], [new NullSafetyRule("Main", Off)]);
		var packagedPrivate = ["pack/Util.hx" => "package pack;\nclass Util { public static function call():Void Hidden.f(); }\n"
			+ "private class Hidden { public static function f():Void { var s:String = null; } }"],
			callsUtil = "class Main { static function main():Void pack.Util.call(); }";
		expectFindings("its packaged module's Off rule reaches a private type", callsUtil, [],
			[new NullSafetyRule("pack.Util", Off)], packagedPrivate);
		// The standard library is checked strictly by default, and an empty-path Off rule leaves it strict; only a rule
		// naming its path or its own `@:nullSafety(Off)` metadata opts it out.
		var library = haxe.io.Path.join([Sys.getEnv("TMPDIR") ?? "/tmp", 'haxeon-null-safety-${Date.now().getTime()}']),
			callsProbe = "class Main { static function main():Void probe.Lib.helper(); }";
		FileSystem.createDirectory(library + "/probe");
		File.saveContent(library + "/probe/Lib.hx", "package probe;\n" + helper);
		expectFindings("std under an empty-path Off rule stays Strict", callsProbe, ['2:26 $assigned'],
			[new NullSafetyRule("", Off)], null, library);
		expectFindings("std under an Off rule naming it", callsProbe, [],
			[new NullSafetyRule("probe", Off)], null, library);
		File.saveContent(library + "/probe/Lib.hx", "package probe;\n@:nullSafety(Off) " + helper);
		expectFindings("std's own Off metadata", callsProbe, [], null, null, library);
		FileTree.remove(library);
		expectFindings("Off metadata under a rule", "@:nullSafety(Off) " + unchecked, [],
			[new NullSafetyRule("", Strict)]);
		// Loose cannot lower Strict: a call still forgets the field's narrowing.
		expectFindings("Loose metadata under a Strict rule", StringTools.replace(narrowing, "@:nullSafety(MODE)",
			"@:nullSafety(Loose)"), ["9:10 Cannot access \"length\" of a nullable value."],
			[new NullSafetyRule("", Strict)]);
		// `warn` reports Strict's findings as warnings, and the program builds.
		var warned = compile(unchecked, [new NullSafetyRule("Main", Warn)]);
		if (warned.failed || warned.diagnostics.length != 1 || warned.diagnostics[0].code != "W1003"
			|| !warned.diagnostics[0].severity.match(Warning))
			throw 'a warn rule should build with one W1003 warning, got ${describe(warned.diagnostics)}';
		// A constructor's initialization findings are its own: the array typed functions without warnings share stays empty, so
		// each compile, in the same process, reports them once.
		var early = "class Main {\n\tfinal name:String;\n\tfunction new() {\n\t\tvar early = name;\n\t\tthis.name = \"p\" + early;\n\t}\n"
			+ "\tstatic function helper():Int return 1;\n\tstatic function main():Void {\n\t\tnew Main();\n\t\thelper();\n\t}\n}\n";
		for (round in 0...2) {
			var once = compile(early, [new NullSafetyRule("Main", Warn)]),
				findings = [for (diagnostic in once.diagnostics) if (diagnostic.code == "W1003") diagnostic];
			if (once.failed || findings.length != 1)
				throw 'compile $round of a constructor reading a field early should give one W1003, got ${describe(once.diagnostics)}';
		}
		// A rebuild that does not type a checked class's constructor again leaves its fields as that constructor set them: what
		// it has of the constructor is its signature alone.
		var session = new Compiler("stdlib");
		session.update("Box.hx",
			"@:nullSafety(Strict) class Box { public final name:String; public function new() { name = \"a\"; } }");
		session.update("Main.hx", "class Main { static function main() { trace(new Box().name); } }");
		session.compile("Main");
		session.update("Main.hx", "class Main { static function main() { trace(new Box().name + 1); } }");
		try {
			var rebuilt = session.compile("Main");
			if (rebuilt.retyped.indexOf("Box.new") >= 0)
				throw 'Box.new was typed again, so this does not test a rebuild without it: ${rebuilt.retyped}';
		} catch (error:CompileError) {
			throw 'a rebuild that kept Box.new reported ${describe(error.diagnostics)}';
		}
		// ADR 0041 Stage 2: Type.createEmptyInstance is rejected under strict null safety when the class (or a base)
		// has a stored non-nullable field with no natural default, allowed when all fields have natural defaults, and
		// allowed under Off.
		var emptyNonNull = "class Base { public var label:String = \"x\"; public function new() {} }\n"
			+ "class Sub extends Base { public var count:Int = 0; public function new() { super(); } }\n"
			+ "class OnlyDefaults { public var count:Int = 0; public var opt:Null<String> = null; public function new() {} }\n"
			+ "class Main { static function main() {\n"
			+ "\tvar a = Type.createEmptyInstance(OnlyDefaults);\n"
			+ "\tvar b = Type.createEmptyInstance(Sub);\n"
			+ "} }";
		expectFindings("Type.createEmptyInstance on class with inherited non-nullable field under Strict", emptyNonNull,
			["6:10 Cannot use Type.createEmptyInstance on \"Sub\": field \"Base.label\" is not nullable and has no natural default."],
			[new NullSafetyRule("Main", Strict)]);
		expectFindings("Type.createEmptyInstance allowed under Off", emptyNonNull, [],
			[new NullSafetyRule("Main", Off)]);
		var emptyWarned = compile(emptyNonNull, [new NullSafetyRule("Main", Warn)]);
		if (emptyWarned.failed || emptyWarned.diagnostics.length != 1 || emptyWarned.diagnostics[0].code != "W1003")
			throw 'Type.createEmptyInstance under warn should build with one W1003, got ${describe(emptyWarned.diagnostics)}';
		// W1009: strict code converting a Dynamic to a type that is not nullable rejects a null there at run time, and says so; a
		// Null<...> target, a type with a natural default, an explicit cast and code that is not strict do not warn.
		var dynamicUses = "@:nullSafety(MODE) class Main {\n"
			+ "\tstatic function len(s:String):Int return s.length;\n"
			+ "\tstatic function main() {\n"
			+ "\t\tvar d:Dynamic = {};\n"
			+ "\t\tvar x:String = d;\n"
			+ "\t\tlen(Reflect.field(d, \"k\"));\n"
			+ "\t\tvar y:Null<String> = d;\n"
			+ "\t\tvar n:Int = d;\n"
			+ "\t\tvar z:String = cast d;\n"
			+ "\t\ttrace(x); trace(y); trace(n); trace(z);\n"
			+ "\t}\n"
			+ "}";
		expectDynamicWarnings("Dynamic to String, Strict", mode(dynamicUses, "Strict"), ["5:18", "6:7"]);
		expectDynamicWarnings("Dynamic to String, Off", mode(dynamicUses, "Off"), []);
		expectDynamicWarnings("Dynamic to String, no metadata (Strict by default)",
			StringTools.replace(dynamicUses, "@:nullSafety(MODE) ", ""), ["5:18", "6:7"]);
		// A type parameter's body is shared by the types it stands for, String and Null<String> alike (a @:generic class's too),
		// so no check can reject the null there: strict code may not convert a Dynamic to one.
		var dynamicToParameter = "@:nullSafety(Strict) class Main {\n"
			+ "\tstatic function fromDynamic<T>(d:Dynamic):T return d;\n"
			+ "\tstatic function asserted<T>(d:Dynamic):T return cast d;\n"
			+ "\tstatic function nullable<T>(d:Dynamic):Null<T> return d;\n"
			+ "\tstatic function main() {\n"
			+ "\t\tvar s:String = fromDynamic(\"a\"), t:String = asserted(\"b\"), u:Null<String> = nullable(\"c\");\n"
			+ "\t\ttrace(s); trace(t); trace(u);\n"
			+ "\t}\n"
			+ "}";
		expectFindings("a Dynamic as a type parameter", dynamicToParameter,
			["2:53 Cannot use a Dynamic value as T: the body is shared by every type T stands for, so a null it holds is not checked; cast it to say it is present, or use Null<T>"]);
		expectFindings("a Dynamic as a type parameter of a @:generic class",
			"@:generic @:nullSafety(Strict) class Box<T> { public final value:T; public function new(d:Dynamic) value = d; }\n"
			+ "@:nullSafety(Strict) class Main { static function main() trace(new Box<String>(\"a\").value); }",
			["1:108 Cannot use a Dynamic value as T: the body is shared by every type T stands for, so a null it holds is not checked; cast it to say it is present, or use Null<T>"]);
		// A type that holds a parameter is checked as any other: the cast rejects the null in the body made for it.
		expectDynamicWarnings("a Dynamic as an array of a type parameter",
			"@:nullSafety(Strict) class Main {\n"
			+ "\tstatic function items<T>(d:Dynamic):Array<T> return d;\n"
			+ "\tstatic function main() { var a:Array<String> = items([\"a\"]); trace(a); }\n"
			+ "}", ["2:54"]);
		Sys.println("PASS: null safety reports what Haxe reports, per mode, metadata and rule");
	}

	static function mode(source:String, mode:String):String
		return StringTools.replace(StringTools.replace(source, "@:nullSafety(Strict)", '@:nullSafety($mode)'),
			"@:nullSafety(MODE)", '@:nullSafety($mode)');

	static function compile(source:String, ?rules:Array<NullSafetyRule>,
			?modules:Map<String, String>, ?standardLibrary:String):{
				failed:Bool,
				diagnostics:Array<Diagnostic>
			} {
		var compiler = new Compiler("stdlib");
		if (standardLibrary != null)
			@:privateAccess compiler.sourceLoader.addStandardLibraryRoot(standardLibrary);
		if (rules != null)
			compiler.options = new CompileOptions({nullSafety: rules});
		if (modules != null)
			for (path => content in modules)
				compiler.update(path, content);
		compiler.update("Main.hx", source);
		try {
			var result = compiler.compile("Main");
			// Haxe's probes keep locals they never read (W1005), and the standard library throws strings, which its lint
			// reports (W1010); neither is null safety's finding, the only kind compared.
			return {
				failed: false,
				diagnostics: [
					for (warning in compiler.warnings(result.moduleNames))
						if (warning.code != "W1005" && warning.code != "W1010") warning
				]
			};
		} catch (error:CompileError) {
			return {failed: true, diagnostics: error.diagnostics};
		}
	}

	/** The null-safety findings of compiling `source`, each as Haxe prints it: `line:column message`, without "Null safety: ". */
	static function expectFindings(label:String, source:String, expected:Array<String>,
			?rules:Array<NullSafetyRule>, ?modules:Map<String, String>, ?standardLibrary:String):Void {
		var result = compile(source, rules, modules, standardLibrary), found:Array<String> = [];
		for (diagnostic in result.diagnostics) {
			if (diagnostic.code != "E1005" || !StringTools.startsWith(diagnostic.message, "Null safety: "))
				throw '$label: unexpected ${diagnostic.format()}';
			var location = diagnostic.span.file.lineColumnAt(diagnostic.span.start);
			found.push('${location.line}:${location.column} ${diagnostic.message.substr("Null safety: ".length)}');
		}
		var missing = [for (item in expected) if (found.indexOf(item) < 0) item],
			extra = [for (item in found) if (expected.indexOf(item) < 0) item];
		if (missing.length > 0 || extra.length > 0)
			throw '$label: missing [${missing.join("; ")}], unexpected [${extra.join("; ")}]';
		if (result.failed != (expected.length > 0))
			throw '$label: the compile ${result.failed ? "failed" : "succeeded"} with ${describe(result.diagnostics)}';
	}

	/** That compiling `source` succeeds with W1009 at each of `locations` (`line:column`), and no other warning. */
	static function expectDynamicWarnings(label:String, source:String, locations:Array<String>):Void {
		var result = compile(source);
		if (result.failed)
			throw '$label: the compile failed with ${describe(result.diagnostics)}';
		var found:Array<String> = [];
		for (diagnostic in result.diagnostics) {
			if (diagnostic.code != "W1009" || !diagnostic.severity.match(Warning))
				throw '$label: unexpected ${diagnostic.format()}';
			var location = diagnostic.span.file.lineColumnAt(diagnostic.span.start);
			found.push('${location.line}:${location.column}');
		}
		if (found.join(",") != locations.join(","))
			throw '$label: expected W1009 at [${locations.join(", ")}], got ${describe(result.diagnostics)}';
	}

	static function describe(diagnostics:Array<Diagnostic>):String
		return '[' + [for (diagnostic in diagnostics) diagnostic.format()].join("; ") + ']';
}

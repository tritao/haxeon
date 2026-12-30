import build.BuildEnvironment;
import build.BuildIntent;
import build.BuildPlanner;
import build.LoweringContext;
import build.NativeArtifactDemand.NativeArtifactDemand;
import build.PlanLowerer;
import build.execution.ExecutionPlan;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.WarningRule;
import compiler.core.Diagnostic;
import compiler.core.Paths;
import platform.HostFiles;
import platform.TargetLayout;
import project.CompilerInputs;
import project.PackageManifest;
import project.ProjectDiscovery;
import project.Sdk;
import runtime.ValueText;
import std.fs.FileTree;
import std.process.Environment;
import std.time.Clock;
import workspace.EditorSources;
import workspace.ProjectWorkspace;

/**
 * A project's `warnings` setting: read from haxeon.toml and haxeon.json, made into rules on each local package's own paths,
 * followed by the command line's (`haxeon build -W`), and passed to the compile and the language server as `--warning=` rules.
 */
class WarningSettingMain {
	static function main():Void {
		testManifest();
		testCompilerInputs();
		testExceptionWarnings();
		println("PASS: warning settings are read, derived per package, ordered with -W, and passed to the compiler");
	}

	static function testManifest():Void {
		function rules(path:String, content:String):String
			return [for (rule in PackageManifest.parse(path, content).warnings) rule.argument()].join(" ");
		var toml = 'version = 1\nentry = "Main"\n', json = '{"version":1,"entry":"Main"';
		expect(rules("app/haxeon.toml", toml + '\n[warnings]\nunused-local = "off"\nall = "error"\n')
			== "all=error unused-local=off", "TOML: all comes first, so a named warning refines it");
		expect(rules("app/haxeon.toml", toml + '\n[warnings]\nnull-default = "warn"\n') == "null-default=warn",
			"TOML single warning");
		expect(rules("app/haxeon.toml", toml) == "", "an absent setting has no rules");
		expect(failure(() -> rules("app/haxeon.toml", toml + '\n[warnings]\nunused-locals = "off"\n'))
			.contains('names no warning "unused-locals"'), "an unknown warning is a manifest error");
		expect(failure(() -> rules("app/haxeon.toml", toml + '\n[warnings]\nall = "loud"\n'))
			.contains('"warnings.all" must be one of "off", "warn", "error"'),
			"an unknown level is a manifest error");
		expect(failure(() -> rules("app/haxeon.toml",
			toml + 'warnings = "off"\n')).contains('"warnings" must be a table'),
			"the setting is a table");
		var migrated = PackageManifest.migrateToToml("app/haxeon.json",
			json + ',"nullSafety":"off","warnings":{"all":"error"}}');
		expect(migrated.contains("[warnings]") && migrated.contains('all = "error"'),
			"migrate keeps the setting: " + migrated);
	}

	static function testCompilerInputs():Void {
		var root = temporaryDirectory("warning-inputs"),
			app = Paths.join([root, "app"]),
			lib = Paths.join([root, "lib"]);
		// A package's rules cover the packages its files declare (CompilerInputs): a file that declares none is its own module.
		write(app, "haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[warnings]\nunused-local = "off"\n\n[package]\nname = "app"\n\n'
			+ '[dependencies]\nlib = { path = "../lib" }\n');
		write(app, "src/Main.hx", "\n");
		write(app, "src/ui/Button.hx", "package ui;\n");
		// A local dependency's own setting applies to the package its files declare.
		write(lib, "haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "lib"\n\n[warnings]\nall = "error"\n');
		write(lib, "src/Value.hx", "package lib;\n");
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			layout = new TargetLayout(environment),
			inputs = CompilerInputs.of(project, layout),
			commandLine = [Needed.present(WarningRule.parse("all=warn"), "warning rule")];
		function spell(rules:Array<WarningRule>):String
			return [for (rule in rules) rule.argument()].join(" ");
		expect(spell(inputs.warnings([])) == "all=error:lib unused-local=off:Main unused-local=off:ui",
			"each package's rules cover its own paths: " + spell(inputs.warnings([])));
		expect(spell(inputs.warnings(commandLine))
			== "all=error:lib unused-local=off:Main unused-local=off:ui all=warn",
			"the command line's rules come after the packages', so they win");
		var output = layout.hashLinkModulePath("main"),
			plan:ExecutionPlan = PlanLowerer.lower(BuildPlanner.project(project, BuildIntent.Build, environment.target,
				NativeArtifactDemand.Shared),
				new LoweringContext(environment, {
					project: project,
					output: output,
					compilerHome: Sdk.current(),
					warnings: commandLine
				})),
			flags:Array<String> = [];
		for (action in plan.actions)
			switch action.action {
				case Compiler(_, arguments, _, _, _):
					flags = [for (argument in arguments) if (argument.startsWith(CompileOptions.WARNING))
						argument];
				default:
			}
		expect(flags.join(" ")
			== "--warning=all=error:lib --warning=unused-local=off:Main --warning=unused-local=off:ui --warning=all=warn",
			"the compile request passes the rules: " + flags.join(" "));
		expect(CompileOptions.fromArguments(flags).warnings.length == 4, "the compiler reads the flags back");
		// The editor's compiler gets the project's rules, so it reports what the build reports.
		var workspace = new ProjectWorkspace();
		workspace.initialize({rootUri: "file://" + app}, new EditorSources());
		var configuration = workspace.configurationFor(Paths.join([app, "src", "Main.hx"]));
		expect(configuration != null && spell(configuration.warnings.copy()) == spell(inputs.warnings([])),
			"the language server's configuration has the build's rules");
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * Strict code that throws a value that is no Exception warns `throw-non-exception` (W1010), and a catch of Dynamic warns
	 * `catch-dynamic` (W1011); code that is not strict keeps to Haxe and does not. A bare `catch (e)` catches Exception, as in
	 * Haxe 4.2, so it does not warn. Each warning's level follows its name's rules.
	 */
	static function testExceptionWarnings():Void {
		function compileWarnings(source:String, ?rules:Array<WarningRule>, compatHaxe:Bool = false):Array<Diagnostic> {
			var compiler = new Compiler("stdlib");
			if (compatHaxe)
				compiler.options = compiler.options.withCompatHaxe(true);
			if (rules != null)
				compiler.options = compiler.options.withWarnings(rules);
			compiler.update("Main.hx", source);
			return compiler.warnings(compiler.compile("Main").moduleNames);
		}
		function strict(body:String):String
			return '@:nullSafety(Strict) class Main {\n  public static function main():Int {\n$body\n    return 0;\n  }\n}';
		function codes(warnings:Array<Diagnostic>):String
			return [for (warning in warnings) warning.code].join(" ");
		// In pure Haxeon, throwing a String lowers directly to `new Exception(...)` with zero W1010 warnings.
		var throwsString = strict('    if (std.process.Environment.arguments().length > 99) throw "bad";');
		expect(compileWarnings(throwsString).length == 0,
			"throwing a String in pure Haxeon auto-lowers to Exception and does not warn");
		// Under compat=haxe, raw String throws are preserved and still warn W1010 in strict code.
		var compatStringThrown = compileWarnings(throwsString, null, true);
		expect(codes(compatStringThrown) == "W1010"
			&& compatStringThrown[0].message.contains("non-Exception value (String)"),
			"throwing a String under compat=haxe still warns W1010: " + describe(compatStringThrown));
		// Throwing a non-String, non-Exception value (e.g. Int) warns W1010 in pure Haxeon strict code.
		var throwsInt = strict('    if (std.process.Environment.arguments().length > 99) throw 42;'),
			thrown = compileWarnings(throwsInt);
		expect(codes(thrown) == "W1010" && thrown[0].message.contains("non-Exception value (Int)"),
			"throwing an Int in strict code warns W1010: " + describe(thrown));
		expect(compileWarnings(strict('    if (std.process.Environment.arguments().length > 99) throw new Exception("bad");'))
			.length == 0,
			"throwing an Exception does not warn");
		expect(compileWarnings('@:nullSafety(Off) class Main { public static function main():Int { if (std.process.Environment.arguments().length > 99) throw 42; return 0; } }')
			.length == 0, "code that is not strict does not warn");
		var catchesDynamic =
			strict('    try std.process.Environment.arguments() catch (e:Dynamic) trace(e);\n    try std.process.Environment.arguments() catch (_:Dynamic) {}'),
			caught = compileWarnings(catchesDynamic);
		expect(codes(caught) == "W1011 W1011" && caught[0].message.contains("Catching Dynamic"),
			"a catch of Dynamic warns W1011, ignored binding or not: " + describe(caught));
		expect(compileWarnings('@:nullSafety(Off) class Main { public static function main():Int { try std.process.Environment.arguments() catch (e:Dynamic) trace(e); return 0; } }')
			.length == 0, "a catch of Dynamic in code that is not strict does not warn");
		// A bare catch is an Exception catch: it reads Exception's fields, and does not warn.
		expect(codes(compileWarnings(strict('    var message:String = try throw new Exception("x") catch (e) e.message;\n'
			+ '    try std.process.Environment.arguments() catch (_) {}\n    if (message != "x") return 1;'))) == "",
			"a bare catch catches Exception and does not warn");
		var notDynamic = try {
			compileWarnings(strict('    try std.process.Environment.arguments() catch (e) e.noSuchField;'));
			"";
		} catch (error:compiler.core.Diagnostic.CompileError) error.diagnostic.format();
		expect(notDynamic.contains("noSuchField"),
			'a bare catch binding is typed Exception, not Dynamic: $notDynamic');
		// The rules set each warning's level by name.
		expect(compileWarnings(throwsInt,
			[Needed.present(WarningRule.parse("throw-non-exception=off"), "warning rule")]).length == 0,
			"throw-non-exception=off leaves W1010 out");
		expect(compileWarnings(catchesDynamic,
			[Needed.present(WarningRule.parse("catch-dynamic=off"), "warning rule")]).length == 0,
			"catch-dynamic=off leaves W1011 out");
		var raised = compileWarnings(catchesDynamic,
			[Needed.present(WarningRule.parse("catch-dynamic=error"), "warning rule")]);
		expect(raised.length == 2 && raised[0].severity.match(Error) && raised[0].code == "W1011",
			"catch-dynamic=error raises W1011 to an error: " + describe(raised));
		var raisedThrow = compileWarnings(throwsInt, [
			Needed.present(WarningRule.parse("all=off"), "warning rule"),
			Needed.present(WarningRule.parse("throw-non-exception=error"), "warning rule")
		]);
		expect(raisedThrow.length == 1 && raisedThrow[0].severity.match(Error) && raisedThrow[0].code == "W1010",
			"throw-non-exception=error refines all=off: " + describe(raisedThrow));
		expect(WarningRule.nameOf(compiler.core.DiagnosticCode.THROW_NON_EXCEPTION) == "throw-non-exception"
			&& WarningRule.nameOf(compiler.core.DiagnosticCode.CATCH_DYNAMIC) == "catch-dynamic",
			"the codes have their names");
	}

	static function describe(diagnostics:Array<Diagnostic>):String
		return '[' + [for (diagnostic in diagnostics) diagnostic.format()].join("; ") + ']';

	static function failure(run:() -> Void):String {
		try {
			run();
		} catch (error:Dynamic)
			return ValueText.of(error);
		return "";
	}

	static function write(root:String, path:String, content:String):Void {
		var absolute = Paths.join([root, path]);
		HostFiles.createDirectory(Paths.directory(absolute));
		HostFiles.writeText(absolute, content);
	}

	static function temporaryDirectory(name:String):String {
		var base = Environment.variable("TMPDIR");
		if (base == null || base == "")
			base = Environment.variable("TEMP");
		if (base == null || base == "")
			base = ".";
		var path = Paths.join([base, 'haxeon-$name-${ValueText.of(Clock.unixTime() * 1000)}']);
		FileTree.removeAll(path).unwrap();
		HostFiles.createDirectory(path);
		return HostFiles.fullPath(path);
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}

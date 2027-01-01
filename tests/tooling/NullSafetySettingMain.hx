import build.BuildEnvironment;
import build.BuildIntent;
import build.BuildPlanner;
import build.LoweringContext;
import build.NativeArtifactDemand.NativeArtifactDemand;
import build.PlanLowerer;
import build.execution.ExecutionPlan;
import cli.HaxeArguments;
import compiler.CompileOptions;
import compiler.NullSafetyRule.NullSafetyMode;
import compiler.core.Paths;
import compiler.driver.CompilationUnitSession;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.service.LanguageService;
import platform.HostFiles;
import platform.TargetLayout;
import project.CompilerInputs;
import project.PackageManifest;
import project.ProjectDiscovery;
import project.Sdk;
import runtime.ValueText;
import std.fs.FileTree;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.process.Environment;
import std.time.Clock;
import workspace.EditorSources;
import workspace.ProjectWorkspace;

/**
 * A project's `nullSafety` setting: read from haxeon.toml and haxeon.json, made into rules on each package's own paths, passed to
 * the compile as `--null-safety=` flags; and Haxe command lines' `--macro nullSafety(...)`, the one macro Haxeon takes.
 */
class NullSafetySettingMain {
	/** The parameters of an `initialize` request that opens the folder at `uri`. */
	static function rootParams(uri:String):JsonValue
		return JsonValue.Object(JsonObject.of([new JsonField("rootUri", JsonValue.Text(uri))]));

	static function main():Void {
		testManifest();
		testCompilerInputs();
		testListedSources();
		testUnits();
		testUndeclaredPackageModules();
		testHaxeMacro();
		println("PASS: null-safety settings are read, derived per package, and passed to the compiler");
	}

	static function testManifest():Void {
		function mode(path:String, content:String):NullSafetyMode
			return PackageManifest.parse(path, content).nullSafety;
		var toml = 'version = 1\nentry = "Main"\n', json = '{"version":1,"entry":"Main"';
		expect(mode("app/haxeon.toml", toml + 'nullSafety = "strict"\n') == NullSafetyMode.Strict, "TOML strict");
		expect(mode("app/haxeon.toml", toml + 'nullSafety = "strict-threaded"\n') == NullSafetyMode.StrictThreaded,
			"TOML strict-threaded");
		expect(mode("app/haxeon.toml", toml) == NullSafetyMode.Strict, "an absent setting defaults to strict");
		expect(mode("app/haxeon.toml", toml + 'nullSafety = "off"\n') == NullSafetyMode.Off, "TOML off");
		for (bad in ['"warn"', '"loose"', '"strict-all"', '"yes"', 'true'])
			expect(failure(() -> mode("app/haxeon.toml", toml + 'nullSafety = $bad\n'))
				.contains('"nullSafety" must be one of "strict", "strict-threaded", "off"'),
				'a manifest refuses nullSafety $bad, naming the valid values');
		var migrated = PackageManifest.migrateToToml("app/haxeon.json", json + ',"inline":false,"nullSafety":"off"}');
		expect(migrated.contains('nullSafety = "off"')
			&& migrated.utf8Bytes().indexOf("inline") < migrated.utf8Bytes().indexOf("nullSafety"),
			"migrate keeps the setting, after inline: " + migrated);
	}

	static function testCompilerInputs():Void {
		var root = temporaryDirectory("null-safety-inputs"),
			app = Paths.join([root, "app"]),
			lib = Paths.join([root, "lib"]),
			plain = Paths.join([root, "plain"]),
			native = Paths.join([root, "native"]);
		// The root package is unscoped (its entry is outside it): a rule per top-level entry of its root.
		write(app, "haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nnullSafety = "strict"\n\n[package]\nname = "app"\n\n'
			+ '[dependencies]\nlib = { path = "../lib" }\n"plain-kit" = { path = "../plain" }\n'
			+ '"app-native" = { path = "../native" }\n');
		for (file in ["src/Main.hx", "src/Util.hx", "src/ui/Button.hx", "src/ui/widgets/Slider.hx"])
			write(app, file, "\n");
		// A dependency's rules cover each top-level entry of each of its roots, scoped or not: rules match the package a type
		// declares, which scoping does not change.
		write(lib, "haxeon.toml",
			'version = 1\nsourceRoots = ["src", "examples"]\nunscopedSourceRoots = ["examples"]\nnullSafety = "strict-threaded"\n\n[package]\nname = "lib"\n');
		write(lib, "src/Value.hx", "\n");
		// A root that is its package's directory: the rule follows the package its files declare.
		write(lib, "src/ui/Widget.hx", "package lib.ui;\n");
		write(lib, "examples/Example.hx", "\n");
		write(plain, "haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nnullSafety = "off"\n\n[package]\nname = "plain-kit"\n');
		write(plain, "src/Plain.hx", "\n");
		// A package's name need be no dot path: its rules are on what its roots hold, not on its name.
		// A native provider has no sources, so no paths of its own, though its name is no dot path.
		write(native, "haxeon.toml", 'version = 1\nsourceRoots = ["."]\n\n[package]\nname = "app-native"\n');
		write(native, "CMakeLists.txt", "\n");
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			layout = new TargetLayout(environment),
			inputs = CompilerInputs.of(project, layout),
			rules = [for (rule in inputs.nullSafety) rule.argument()];
		// Packages come dependencies first; `app` uses default `"strict"`, so only non-strict packages emit rules.
		expect(rules.join(" ") == "strict-threaded:Example strict-threaded:Value strict-threaded:lib.ui off:Plain",
			"each non-strict package's rules cover its own paths: " + rules.join(" "));
		var output = layout.hashLinkModulePath("main");
		function compileArguments(selfHosted:Bool):Array<String> {
			var plan:ExecutionPlan = PlanLowerer.lower(BuildPlanner.project(project, BuildIntent.Build,
				environment.target,
				NativeArtifactDemand.Shared),
				new LoweringContext(environment, {
					project: project,
					output: output,
					compilerHome: Sdk.current(),
					selfHosted: selfHosted
				}));
			for (action in plan.actions)
				if (action.id.value.startsWith("compile-project:"))
					switch action.action {
						case Compiler(_, arguments, _, _, _):
							return arguments;
						default:
					}
			throw "the plan has no compile";
		}
		function nullSafetyFlags(selfHosted:Bool):Array<String>
			return [for (argument in compileArguments(selfHosted)) if (argument.startsWith("--null-safety=")) argument];
		var flags = nullSafetyFlags(false);
		expect(flags.join(" ")
			== "--null-safety=strict-threaded:Example --null-safety=strict-threaded:Value --null-safety=strict-threaded:lib.ui --null-safety=off:Plain",
			"the compile request passes the rules: " + flags.join(" "));
		expect(CompileOptions.fromArguments(flags).nullSafety.length == 4, "the compiler reads the flags back");
		expect(nullSafetyFlags(true).join(" ") == flags.join(" "),
			"a self-hosted compile, by the bootstrap compiler, passes the same rules");
		// The editor's compiler gets the same rules, so it reports what the build reports.
		var service = new LanguageService("stdlib"), workspace = new ProjectWorkspace();
		workspace.initialize(rootParams("file://" + app), new EditorSources());
		var configuration = Needed.present(workspace.configurationFor(Paths.join([app, "src", "Main.hx"])),
			"the language server's configuration of the build");
		expect([for (rule in configuration.nullSafety) rule.argument()].join(" ") == rules.join(" "),
			"the language server's configuration has the build's rules");
		service.configure(configuration.id,
			configuration.scopeId, configuration.defines.copy(), configuration.ffi,
			configuration.ffiIdentity, configuration.nullSafety.copy());
		expect(service.compiler.options.nullSafety.length == 4, "the language service's compiler takes them");
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * A dependency compiles as a unit of its own, and its manifest's settings hold there as in a whole program's compile: a
	 * kit set to "off" is not compiled strict when a program builds it.
	 */
	static function testUnits():Void {
		var root = temporaryDirectory("null-safety-units"),
			app = Paths.join([root, "app"]),
			lib = Paths.join([root, "lib"]);
		write(app, "haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n[dependencies]\nlib = { path = "../lib" }\n');
		write(app, "src/Main.hx", "\n");
		write(lib, "haxeon.toml",
			'version = 1\nsourceRoots = ["src", "examples"]\nunscopedSourceRoots = ["examples"]\nnullSafety = "off"\n\n[package]\nname = "lib"\n\n[warnings]\nunused-local = "off"\n');
		write(lib, "src/Value.hx", "\n");
		write(lib, "examples/Example.hx", "\n");
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			layout = new TargetLayout(environment),
			plan:ExecutionPlan = PlanLowerer.lower(BuildPlanner.project(project, BuildIntent.Build, environment.target,
				NativeArtifactDemand.Shared),
				new LoweringContext(environment, {
					project: project,
					output: layout.hashLinkModulePath("main"),
					compilerHome: Sdk.current(),
					selfHosted: false
				})),
			unit:Null<Array<String>> = null;
		for (action in plan.actions)
			if (action.id.value.startsWith("compile-unit:lib:"))
				switch action.action {
					case Compiler(_, arguments, _, _, _):
						unit = arguments;
					default:
				}
		var arguments = Needed.present(unit, "lib's unit compile");
		function flags(prefix:String):String
			return [for (argument in arguments) if (argument.startsWith(prefix)) argument].join(" ");
		expect(flags("--null-safety=") == "--null-safety=off:Example --null-safety=off:Value",
			"the unit passes its package's null-safety rules: " + flags("--null-safety="));
		expect(flags("--warning=") == "--warning=unused-local=off:Example --warning=unused-local=off:Value",
			"the unit passes its package's warning levels: " + flags("--warning="));
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * A file of a dependency's scoped root that declares no package is the module its declaration names, `Value2`, in the unit
	 * compile as in a whole program's (`ModulePath.inPackageRoot`): its package's settings, rules on that module, reach it either
	 * way, and so the build reports the same with the unit cache on or off. The package's name is no dot path.
	 */
	static function testUndeclaredPackageModules():Void {
		var root = temporaryDirectory("null-safety-undeclared"),
			app = Paths.join([root, "app"]),
			kit = Paths.join([root, "kit"]);
		write(app, "haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n'
			+ '[dependencies]\n"value-kit" = { path = "../kit" }\n');
		write(app, "src/Main.hx", "class Main {\n\tstatic function main():Void\n\t\ttrace(Value2.get());\n}\n");
		write(kit, "haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nnullSafety = "off"\n\n[package]\nname = "value-kit"\n\n'
			+ '[warnings]\nunused-local = "off"\n');
		write(kit, "src/Value2.hx", "class Value2 {\n"
			+ "\tpublic static function get():Int {\n"
			+ "\t\tvar unused = 1;\n"
			+ "\t\tvar text:String = maybe();\n"
			+ "\t\treturn text.byteLength();\n"
			+ "\t}\n"
			+ "\tstatic function maybe():Null<String>\n"
			+ "\t\treturn null;\n"
			+ "}\n");
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Paths.join([project.root, "build"])),
			layout = new TargetLayout(environment),
			plan:ExecutionPlan = PlanLowerer.lower(BuildPlanner.project(project, BuildIntent.Build, environment.target,
				NativeArtifactDemand.Shared),
				new LoweringContext(environment, {
					project: project,
					output: layout.hashLinkModulePath("main"),
					compilerHome: Sdk.current(),
					selfHosted: false
				})),
			unit:Null<Array<String>> = null,
			program:Null<Array<String>> = null;
		for (action in plan.actions)
			switch action.action {
				case Compiler(_, arguments, _, _, _):
					if (action.id.value.startsWith("compile-unit:value-kit:"))
						unit = arguments;
					else if (action.id.value.startsWith("compile-project:"))
						program = arguments;
				default:
			}
		var unitArguments = Needed.present(unit, "the kit's unit compile"),
			programArguments = Needed.present(program, "the program's compile");
		// The build writes each compile's list of sources as it runs it.
		var kitSources = [Paths.join([kit, "src/Value2.hx"])];
		function writeSources(arguments:Array<String>, sources:Array<String>):Void
			for (argument in arguments)
				if (argument.startsWith("--sources-file=")) {
					var manifest = argument.removePrefix("--sources-file=");
					HostFiles.createDirectory(Paths.directory(manifest));
					HostFiles.writeText(manifest, sources.join("\n") + "\n");
				}
		writeSources(unitArguments, kitSources);
		writeSources(programArguments, [Paths.join([app, "src/Main.hx"])].concat(kitSources));
		var discovered = CompilationUnitSession.discoverDependencyPackages(CompilerArguments.parse(unitArguments));
		expect(discovered.length == 1 && discovered[0].moduleNames.join(" ") == "Value2",
			"the unit names the file that declares no package by its declaration: "
			+ [for (unit in discovered) unit.moduleNames.join(" ")].join(", "));
		var uncached = [
			for (argument in programArguments)
				if (!argument.startsWith("--unit-")) argument
		].concat(["--unit-cache=off"]);
		for (what in [
			"the unit compile",
			"the program's compile with the unit cache",
			"the program's compile without the unit cache"
		]) {
			var printed:Array<String> = [];
			function diagnostics(text:String):Void
				printed.push(text);
			try {
				if (what == "the unit compile")
					CompilerDriver.compileUnit(CompilerArguments.parse(unitArguments), null, new CompilerSession(),
						null,
						diagnostics);
				else
					CompilerDriver.compile(CompilerArguments.parse(what == "the program's compile with the unit cache"
						? programArguments : uncached), null, new CompilerSession(), null, null, diagnostics);
			} catch (error:Dynamic)
				throw '$what failed: ' + ValueText.of(error);
			var text = printed.join("\n");
			expect(!text.contains("Null safety"), '$what respects the kit\'s off null-safety rule: $text');
			expect(!text.contains("W1005"), '$what leaves out the unused local the kit turns off: $text');
		}
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * A manifest that lists its `sources` compiles those, but the modules they import come from its roots too, so the
	 * package's setting covers what the roots hold, and not only the files listed.
	 */
	static function testListedSources():Void {
		var root = temporaryDirectory("null-safety-listed"), app = Paths.join([root, "app"]);
		write(app, "haxeon.toml",
			'version = 1\nentry = "Main"\nsources = ["src/Main.hx"]\nsourceRoots = ["src", "../shared"]\nnullSafety = "off"\n\n[package]\nname = "app"\n');
		write(app, "src/Main.hx", "\n");
		write(app, "src/Helper.hx", "\n");
		write(root, "shared/Fixture.hx", "\n");
		write(root, "shared/parts/Part.hx", "package parts;\n");
		var project = ProjectDiscovery.discover(Paths.join([app, "haxeon.toml"])),
			layout = new TargetLayout(new BuildEnvironment(project.root, Paths.join([project.root, "build"]))),
			rules = [for (rule in CompilerInputs.of(project, layout).nullSafety) rule.argument()];
		std.Comparison.sort(rules);
		expect(rules.join(" ") == "off:Fixture off:Helper off:Main off:parts",
			"a listed package's rules cover what its roots hold: " + rules.join(" "));
		FileTree.removeAll(root).unwrap();
	}

	static function testHaxeMacro():Void {
		function rule(call:String):String {
			var parsed = HaxeArguments.nullSafetyMacro(call);
			return parsed == null ? "none" : parsed.argument();
		}
		expect(rule('nullSafety("app", Strict)') == "strict:app", "a package in double quotes");
		expect(rule("haxe.macro.Compiler.nullSafety('pkg.sub', StrictThreaded, false)")
			== "strict-threaded:pkg.sub:shallow",
			"the qualified call, single quotes, not recursive");
		expect(rule("nullSafety('pkg')") == "strict:pkg", "the mode defaults to Strict, recursive");
		expect(rule('nullSafety("")') == "strict", "the empty path is everything");
		expect(rule("nullSafety('app.Main', NullSafetyMode.Off, true)") == "off:app.Main", "a qualified mode");
		expect(rule("nullSafety('app', haxe.macro.Compiler.NullSafetyMode.Strict)") == "strict:app",
			"a fully qualified mode");
		for (other in [
			"include('app')",
			"nullSafety('app', Bogus)",
			"nullSafety('a-b', Strict)",
			"nullSafety(app, Strict)",
			"nullSafety('app', Strict, maybe)",
			"keep('app')"
		])
			expect(rule(other) == "none", 'not the null-safety macro: $other');
		var directory = temporaryDirectory("null-safety-macro"),
			compilation = HaxeArguments.parse([
				"-cp", "src", "-main", "Main", "--hl", "out.hl", "--macro", 'nullSafety("app", Strict)', "--macro",
				"haxe.macro.Compiler.nullSafety('lib.sub', Loose, false)"
			], directory)[0];
		expect([for (rule in compilation.nullSafety) rule.argument()].join(" ") == "strict:app strict:lib.sub:shallow",
			"a compilation carries its rules in order");
		expect(HaxeArguments.parse(["-main", "Main"], directory)[0].nullSafety.length == 0,
			"a command line is off by default");
		var message = failure(() -> HaxeArguments.parse(["-main", "Main", "--macro", "include('app')"], directory));
		expect(message.contains("--macro include('app')"), "another macro is still unsupported: " + message);
		FileTree.removeAll(directory).unwrap();
	}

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

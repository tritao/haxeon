import build.BuildEnvironment;
import build.BuildIntent;
import build.BuildPlanner;
import build.NativeArtifactDemand.NativeArtifactDemand;
import build.TargetLayout;
import build.execution.ExecutionPlan;
import build.lowering.LoweringContext;
import build.lowering.PlanLowerer;
import compiler.CompileOptions;
import compiler.WarningRule;
import compiler.service.LanguageService;
import editor.lsp.ProjectWorkspace;
import haxe.io.Path;
import haxeon.io.FileTree;
import project.CompilerInputs;
import project.PackageManifest;
import project.ProjectDiscovery;
import sys.FileSystem;
import sys.io.File;

/**
 * A project's `warnings` setting: read from haxeon.toml and haxeon.json, made into rules on each local package's own paths,
 * followed by the command line's (`haxeon build -W`), and passed to the compile and the language server as `--warning=` rules.
 */
class WarningSettingMain {
	static function main():Void {
		testManifest();
		testCompilerInputs();
		Sys.println("PASS: warning settings are read, derived per package, ordered with -W, and passed to the compiler");
	}

	static function testManifest():Void {
		function rules(path:String, content:String):String
			return [for (rule in PackageManifest.parse(path, content).warnings) rule.argument()].join(" ");
		var toml = 'version = 1\nentry = "Main"\n', json = '{"version":1,"entry":"Main"';
		expect(rules("app/haxeon.toml", toml + '\n[warnings]\nunused-local = "off"\nall = "error"\n')
			== "all=error unused-local=off", "TOML: all comes first, so a named warning refines it");
		expect(rules("app/haxeon.json", json + ',"warnings":{"null-default":"warn"}}') == "null-default=warn", "JSON");
		expect(rules("app/haxeon.toml", toml) == "", "an absent setting has no rules");
		expect(failure(() -> rules("app/haxeon.json", json + ',"warnings":{"unused-locals":"off"}}'))
			.indexOf('names no warning "unused-locals"') >= 0, "an unknown warning is a manifest error");
		expect(failure(() -> rules("app/haxeon.json", json + ',"warnings":{"all":"loud"}}'))
			.indexOf('"warnings.all" must be one of "off", "warn", "error"') >= 0,
			"an unknown level is a manifest error");
		expect(failure(() -> rules("app/haxeon.json",
			json + ',"warnings":"off"}')).indexOf('"warnings" must be a table') >= 0,
			"the setting is a table");
		var migrated = PackageManifest.migrateToToml("app/haxeon.json",
			json + ',"nullSafety":"warn","warnings":{"all":"error"}}');
		expect(migrated.indexOf("[warnings]") >= 0 && migrated.indexOf('all = "error"') >= 0,
			"migrate keeps the setting: " + migrated);
	}

	static function testCompilerInputs():Void {
		var root = temporaryDirectory("warning-inputs"),
			app = Path.join([root, "app"]),
			lib = Path.join([root, "lib"]);
		// The root package is unscoped (its entry is outside it): a rule per top-level entry of its root.
		write(app, "haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[warnings]\nunused-local = "off"\n\n[package]\nname = "app"\n\n'
			+ '[dependencies]\nlib = { path = "../lib" }\n');
		for (file in ["src/Main.hx", "src/ui/Button.hx"])
			write(app, file, "\n");
		// A local dependency's own setting applies to its own package.
		write(lib, "haxeon.json",
			'{"version":1,"package":{"name":"lib"},"sourceRoots":["src"],"warnings":{"all":"error"}}');
		write(lib, "src/Value.hx", "\n");
		var project = ProjectDiscovery.discover(Path.join([app, "haxeon.toml"])),
			environment = new BuildEnvironment(project.root, Path.join([project.root, "build"])),
			layout = new TargetLayout(environment),
			inputs = CompilerInputs.of(project, layout),
			commandLine = [WarningRule.parse("all=warn")];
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
				new LoweringContext(environment, null, project, output, build.HaxeonSdk.current(), null, false, null,
				null, null,
				null, true, null, null, false, null, null, null, commandLine)),
			flags:Array<String> = [];
		for (action in plan.actions)
			switch action.action {
				case Compiler(_, arguments, _, _, _):
					flags = [for (argument in arguments) if (StringTools.startsWith(argument, CompileOptions.WARNING))
						argument];
				default:
			}
		expect(flags.join(" ")
			== "--warning=all=error:lib --warning=unused-local=off:Main --warning=unused-local=off:ui --warning=all=warn",
			"the compile request passes the rules: " + flags.join(" "));
		expect(CompileOptions.fromArguments(flags).warnings.length == 4, "the compiler reads the flags back");
		// The editor's compiler gets the project's rules, so it reports what the build reports.
		var service = new LanguageService(), workspace = new ProjectWorkspace();
		workspace.initialize({rootUri: "file://" + app}, service);
		var configuration = workspace.configurationFor(Path.join([app, "src", "Main.hx"]));
		expect(configuration != null && spell(configuration.warnings.copy()) == spell(inputs.warnings([])),
			"the language server's configuration has the build's rules");
		FileTree.remove(root);
	}

	static function failure(run:() -> Void):String {
		try {
			run();
		} catch (error:Dynamic)
			return Std.string(error);
		return "";
	}

	static function write(root:String, path:String, content:String):Void {
		var absolute = Path.join([root, path]);
		FileSystem.createDirectory(Path.directory(absolute));
		File.saveContent(absolute, content);
	}

	static function temporaryDirectory(name:String):String {
		var base = Sys.getEnv("TMPDIR");
		if (base == null || base == "")
			base = Sys.getEnv("TEMP");
		if (base == null || base == "")
			base = ".";
		var path = Path.join([base, 'haxeon-$name-${Std.string(Date.now().getTime())}']);
		FileTree.remove(path);
		FileSystem.createDirectory(path);
		return FileSystem.fullPath(path);
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}

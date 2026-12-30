import build.BuildEnvironment;
import build.BuildIntent;
import build.BuildPlanner;
import build.LoweringContext;
import build.NativeArtifactDemand.NativeArtifactDemand;
import build.PlanLowerer;
import build.WorkspaceBuild;
import build.WorkspaceManifest;
import build.execution.ExecutionPlan;
import cli.CliBuildOptions;
import cli.CliHelp;
import compiler.CompileOptions;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import platform.HostSystem;
import platform.TargetLayout;
import project.CompilerInputs;
import project.PackageManifest;
import project.ProjectDiscovery;
import project.Sdk;
import runtime.ValueText;
import std.fs.FileTree;
import std.process.Environment;
import std.time.Clock;

/**
 * `--warnings-as-errors` (CLI flag) and `warningsAsErrors = true` (haxeon.toml):
 * - Clean projects pass with warnings-as-errors enabled.
 * - Projects with W1005 pass without warnings-as-errors (warning reported) and fail with it (error reported).
 * - Warm compiler sessions and stored build results honor warnings-as-errors without rebuilding.
 * - Explicit `[warnings] unused-local = "off"` stays suppressed even with warnings-as-errors enabled.
 * - `workspace check --warnings-as-errors` passes `--warnings-as-errors` to every member check action.
 */
class WarningsAsErrorsMain {
	static final CLEAN_MAIN = "class Main { public static function main():Int return 0; }";
	static final WARNING_MAIN = "class Main { public static function main():Int { var unused = 1; return 0; } }";

	static function main():Void {
		testManifest();
		testCompileOptions();
		testCliOptionsAndHelp();
		testDriverWarmAndStored();
		testInputsAndWorkspaceLowering();
		println("PASS: --warnings-as-errors and manifest warningsAsErrors work across compiler, warm sessions, stored builds, and workspace check");
	}

	static function testManifest():Void {
		var base = 'version = 1\nentry = "Main"\n';
		expect(!PackageManifest.parse("app/haxeon.toml", base).warningsAsErrors,
			"warningsAsErrors defaults to false");
		var enabled = PackageManifest.parse("app/haxeon.toml", base + 'warningsAsErrors = true\n');
		expect(enabled.warningsAsErrors, "warningsAsErrors = true is parsed");
		expect(enabled.withInlining(false).warningsAsErrors, "withInlining preserves warningsAsErrors");
		expect(enabled.withCompatHaxe(true).warningsAsErrors, "withCompatHaxe preserves warningsAsErrors");
		expect(enabled.withGeneratedEntry("TestMain", "gen").warningsAsErrors,
			"withGeneratedEntry preserves warningsAsErrors");
		expect(!PackageManifest.parse("app/haxeon.toml", base + 'warningsAsErrors = false\n').warningsAsErrors,
			"warningsAsErrors = false is parsed");
		var error = failure(() -> PackageManifest.parse("app/haxeon.toml", base + 'warningsAsErrors = "yes"\n'));
		expect(error.contains("warningsAsErrors"), 'non-boolean warningsAsErrors is rejected: $error');
	}

	static function testCompileOptions():Void {
		var off = new CompileOptions();
		var on = CompileOptions.fromArguments([CompileOptions.WARNINGS_AS_ERRORS]);
		expect(!off.warningsAsErrors, "CompileOptions.warningsAsErrors defaults to false");
		expect(on.warningsAsErrors, "fromArguments reads --warnings-as-errors");
		expect(CompileOptions.isFlag(CompileOptions.WARNINGS_AS_ERRORS), "isFlag recognizes --warnings-as-errors");
		expect(on.arguments().indexOf(CompileOptions.WARNINGS_AS_ERRORS) >= 0,
			"arguments writes --warnings-as-errors back");
		expect(off.arguments().indexOf(CompileOptions.WARNINGS_AS_ERRORS) < 0,
			"arguments omits --warnings-as-errors when false");
		expect(on.key() == off.key(), "key excludes --warnings-as-errors so sessions stay warm");
		expect(on.baseKey() == off.baseKey(), "baseKey excludes --warnings-as-errors");
		expect(on.withWarningsAsErrors(false).warningsAsErrors == false, "withWarningsAsErrors(false)");
		expect(off.withWarningsAsErrors(true).warningsAsErrors == true, "withWarningsAsErrors(true)");
	}

	static function testCliOptionsAndHelp():Void {
		var parsed = CliBuildOptions.parse(["--warnings-as-errors"]);
		expect(parsed.warningsAsErrors, "CliBuildOptions.parse reads --warnings-as-errors");
		expect(!CliBuildOptions.parse([]).warningsAsErrors, "CliBuildOptions.parse defaults warningsAsErrors to false");
		expect(!CliBuildOptions.programOptions("development", Minimal, false, false, []).warningsAsErrors,
			"programOptions defaults warningsAsErrors to false");
		for (cmd in ["build", "run", "test", "check", "workspace"]) {
			var help = CliHelp.command(cmd);
			expect(help != null && help.contains("--warnings-as-errors"),
				'help for "$cmd" documents --warnings-as-errors');
		}
	}

	static function testDriverWarmAndStored():Void {
		var root = temporaryDirectory("warnings-as-errors-driver");
		try {
			// 1. Clean project with --warnings-as-errors: PASS.
			write(root, "clean/Main.hx", CLEAN_MAIN);
			var cleanOut = Paths.join([root, "clean/main"]);
			var cleanMessages:Array<String> = [];
			CompilerDriver.check(CompilerArguments.parse([
				"--no-output",
				"--target=hl",
				"--stdlib=stdlib",
				"--entry=Main",
				"--root=" + Paths.join([root, "clean"]),
				"--output=" + cleanOut,
				"--warnings-as-errors",
				"--diagnostic-format=short",
				Paths.join([root, "clean/Main.hx"])
			]), null, new CompilerSession(), null, text -> cleanMessages.push(text));
			expect(cleanMessages.length == 0,
				"clean project with --warnings-as-errors emits nothing: " + cleanMessages.join("\n"));

			// 2. Project with W1005 on a single warm CompilerSession:
			//    - without flag: PASS, warning printed
			//    - with flag: FAIL, CompileError with W1005 Error severity
			//    - without flag again: PASS, warning printed
			//    - with --warning=unused-local=off and --warnings-as-errors: PASS, nothing emitted
			write(root, "warn/Main.hx", WARNING_MAIN);
			var warnFile = Paths.join([root, "warn/Main.hx"]);
			var warnRoot = Paths.join([root, "warn"]);
			var warnOut = Paths.join([root, "warn/main"]);
			var warmSession = new CompilerSession();

			function checkArgs(extra:Array<String>):Array<String>
				return [
					"--no-output",
					"--target=hl",
					"--stdlib=stdlib",
					"--entry=Main",
					"--root=" + warnRoot,
					"--output=" + warnOut,
					"--diagnostic-format=short"
				].concat(extra).concat([warnFile]);

			var firstWarnings:Array<String> = [];
			CompilerDriver.check(CompilerArguments.parse(checkArgs([])), null, warmSession, null,
				text -> firstWarnings.push(text));
			expect(firstWarnings.join("\n").contains("W1005"),
				"W1005 without --warnings-as-errors passes and prints warning: " + firstWarnings.join("\n"));

			var errorWarnings:Array<String> = [];
			var failedWith =
				checkFailure(() -> CompilerDriver.check(CompilerArguments.parse(checkArgs(["--warnings-as-errors"])),
				null, warmSession, null,
				text -> errorWarnings.push(text)));
			expect(failedWith != null && failedWith.diagnostics.length == 1
				&& failedWith.diagnostics[0].code == "W1005"
				&& failedWith.diagnostics[0].severity.match(Error),
				"W1005 with --warnings-as-errors on warm session fails with error W1005");
			expect(errorWarnings.length == 0,
				"W1005 raised to error is not reported as a non-fatal warning");

			var thirdWarnings:Array<String> = [];
			CompilerDriver.check(CompilerArguments.parse(checkArgs([])), null, warmSession, null,
				text -> thirdWarnings.push(text));
			expect(thirdWarnings.join("\n").contains("W1005"),
				"warm session without --warnings-as-errors passes again");

			var suppressedWarnings:Array<String> = [];
			CompilerDriver.check(CompilerArguments.parse(checkArgs([
				"--warning=unused-local=off",
				"--warnings-as-errors"
			])), null, warmSession, null, text -> suppressedWarnings.push(text));
			expect(suppressedWarnings.length == 0,
				"suppressed warning stays suppressed even with --warnings-as-errors");

			// 3. Stored build result: first compile without flag succeeds and stores W1005;
			//    second compile answered from the store WITH --warnings-as-errors fails with error W1005.
			var storeDir = Paths.join([root, "store"]);
			var buildOut = Paths.join([root, "warn/main.hl"]);
			function buildArgs(extra:Array<String>):Array<String>
				return [
					"--target=hl",
					"--stdlib=stdlib",
					"--entry=Main",
					"--root=" + warnRoot,
					"--output=" + buildOut,
					"--build-cache=" + storeDir,
					"--diagnostic-format=short",
					"--no-keep-session"
				].concat(extra).concat([warnFile]);

			var coldMessages:Array<String> = [];
			CompilerDriver.compileOnce(CompilerArguments.parse(buildArgs([])), _ -> {}, new CompilerSession(),
				text -> coldMessages.push(text));
			expect(coldMessages.join("\n").contains("W1005"),
				"stored build first run warns W1005");

			var storedFailure =
				checkFailure(() -> CompilerDriver.compileOnce(CompilerArguments.parse(buildArgs(["--warnings-as-errors"])),
				_ -> {}, new CompilerSession(),
				_ -> {}));
			expect(storedFailure != null && storedFailure.diagnostics.length == 1
				&& storedFailure.diagnostics[0].code == "W1005"
				&& storedFailure.diagnostics[0].severity.match(Error),
				"stored build answered with --warnings-as-errors fails with error W1005");
		} catch (error:Exception) {
			FileTree.removeAll(root).unwrap();
			throw error;
		}
		FileTree.removeAll(root).unwrap();
	}

	static function testInputsAndWorkspaceLowering():Void {
		var root = temporaryDirectory("warnings-as-errors-ws");
		try {
			var strictApp = Paths.join([root, "strict_app"]);
			var warnApp = Paths.join([root, "warn_app"]);
			var cleanApp = Paths.join([root, "clean_app"]);

			write(strictApp, "haxeon.toml",
				'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nwarningsAsErrors = true\n\n[warnings]\nunused-private = "off"\n\n[package]\nname = "strict_app"\n');
			write(strictApp, "src/Main.hx", CLEAN_MAIN);

			write(warnApp, "haxeon.toml",
				'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "warn_app"\n');
			write(warnApp, "src/Main.hx", WARNING_MAIN);

			write(cleanApp, "haxeon.toml",
				'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "clean_app"\n');
			write(cleanApp, "src/Main.hx", CLEAN_MAIN);

			// Manifest warningsAsErrors sets CompilerInputs.warningsAsErrors and prepends all=error:<path>
			var strictProject = ProjectDiscovery.discover(Paths.join([strictApp, "haxeon.toml"]));
			var env = new BuildEnvironment(strictProject.root, Paths.join([strictProject.root, "build"]));
			var layout = new TargetLayout(env);
			var inputs = CompilerInputs.of(strictProject, layout);
			expect(inputs.warningsAsErrors, "CompilerInputs.warningsAsErrors reflects manifest");
			var spelled = [for (r in inputs.warnings([])) r.argument()].join(" ");
			expect(spelled == "all=error:Main unused-private=off:Main",
				'manifest warningsAsErrors precedes [warnings] entries: $spelled');

			var strictPlan:ExecutionPlan = PlanLowerer.lower(BuildPlanner.project(strictProject, BuildIntent.Build,
				env.target, NativeArtifactDemand.None),
				new LoweringContext(env, {
					project: strictProject,
					output: Paths.join([strictProject.buildDirectory, "check", "main"]),
					compilerHome: Sdk.current(),
					checkOnly: true
				}));
			expect(compilerArgsOf(strictPlan).indexOf(CompileOptions.WARNINGS_AS_ERRORS) >= 0,
				"project with warningsAsErrors = true emits --warnings-as-errors");

			// Workspace check lowering with and without --warnings-as-errors
			write(root, "ws.workspace.toml",
				'version = 1\nprojects = [\n  { name = "strict_app", path = "strict_app/haxeon.toml" },\n  { name = "warn_app", path = "warn_app/haxeon.toml" },\n  { name = "clean_app", path = "clean_app/haxeon.toml" }\n]\n');
			var ws = WorkspaceManifest.load(Paths.join([root, "ws.workspace.toml"]));
			var sdkHome = Sdk.current();
			if (sdkHome == null)
				throw new Exception("missing SDK");

			var loweredDefault = WorkspaceBuild.lower(ws, ws.projects, ProjectDiscovery.discover, sdkHome,
				[], true, false);
			for (member in loweredDefault.projects) {
				var hasFlag = memberHasFlag(loweredDefault.plan, member.actions, CompileOptions.WARNINGS_AS_ERRORS);
				expect(hasFlag == (member.name == "strict_app"),
					'default workspace check: ${member.name} has --warnings-as-errors=$hasFlag');
			}

			var loweredStrict = WorkspaceBuild.lower(ws, ws.projects, ProjectDiscovery.discover, sdkHome,
				[], true, true);
			for (member in loweredStrict.projects) {
				var hasFlag = memberHasFlag(loweredStrict.plan, member.actions, CompileOptions.WARNINGS_AS_ERRORS);
				expect(hasFlag,
					'workspace check --warnings-as-errors: ${member.name} must have --warnings-as-errors');
			}
		} catch (error:Exception) {
			FileTree.removeAll(root).unwrap();
			throw error;
		}
		FileTree.removeAll(root).unwrap();
	}

	static function compilerArgsOf(plan:ExecutionPlan):Array<String> {
		for (action in plan.actions)
			switch action.action {
				case Compiler(_, arguments, _, _, _):
					return arguments;
				default:
			}
		return [];
	}

	static function memberHasFlag(plan:ExecutionPlan, ids:Array<build.execution.ActionId>, flag:String):Bool {
		for (id in ids) {
			var action = plan.action(id);
			if (action == null)
				continue;
			switch action.action {
				case Compiler(_, arguments, _, _, _):
					if (arguments.indexOf(flag) >= 0)
						return true;
				default:
			}
		}
		return false;
	}

	static function checkFailure(run:() -> Void):Null<CompileError> {
		try {
			run();
			return null;
		} catch (error:CompileError) {
			return error;
		}
	}

	static function failure(run:() -> Void):String {
		try {
			run();
		} catch (error:Exception)
			return error.message;
		return "";
	}

	static function write(root:String, path:String, content:String):Void {
		var absolute = Paths.join([root, path]);
		HostFiles.createDirectory(Paths.directory(absolute));
		HostFiles.writeText(absolute, content);
	}

	static function temporaryDirectory(name:String):String {
		var rawBase = Environment.variable("TMPDIR");
		if (rawBase == null || rawBase == "")
			rawBase = Environment.variable("TEMP");
		var base:String = rawBase != null && rawBase != ""
			? rawBase : (HostSystem.systemName() == "Windows" ? "." : "/tmp");
		var path = Paths.join([base, 'haxeon-$name-${ValueText.of(Clock.unixTime() * 1000)}']);
		FileTree.removeAll(path).unwrap();
		HostFiles.createDirectory(path);
		return HostFiles.fullPath(path);
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw new Exception(message);
	}
}

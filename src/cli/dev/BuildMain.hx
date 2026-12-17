package cli.dev;

import haxe.io.Path;
import build.BuildEnvironment;
import build.BuildPlanner;
import build.HashLinkPath;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionKind;
import build.execution.ExecutionPlan;
import build.execution.Executor;
import build.execution.ProcessRunner;
import build.LoweringContext;
import build.PlanLowerer;
import build.Sdk;
import sys.FileSystem;
import sys.io.File;

/** Cross-platform entry point for Haxeon's build and bootstrap workflow. */
@:nullSafety(Strict)
class BuildMain {
	static var environment:Null<BuildEnvironment> = null;
	static var processActionNumber = 0;

	static function currentEnvironment():BuildEnvironment {
		var current = environment;
		if (current == null)
			throw new haxe.Exception("Build environment is not initialized");
		return current;
	}

	public static function main():Void {
		environment = BuildEnvironment.fromCurrentDirectory("out");
		var arguments = Sys.args();
		var command = arguments.length == 0 ? "help" : arguments.shift();
		var status = switch command {
			case "native": native(arguments);
			case "bootstrap": bootstrap(false);
			case "bootstrap-self": bootstrap(true);
			case "test": test(arguments);
			case "doctor": doctor();
			case "help", "--help", "-h": usage();
			case _:
				Sys.stderr().writeString('Unknown command: $command\n');
				usage(2);
		};
		Sys.exit(status);
	}

	static function native(arguments:Array<String>):Int
		return buildNative(currentEnvironment(), arguments.length == 0 ? null : arguments[0]);

	/**
	 * The CMake build of the VM, `preset` or the host's default, with the programs it runs unless `vmOnly`. The VM is
	 * published by rename, never written in place, so a process running it, this one included, can rebuild it.
	 */
	public static function buildNative(environment:BuildEnvironment, ?preset:String, vmOnly:Bool = false):Int {
		if (preset == null)
			preset = Sys.systemName() == "Windows" ? "windows-msvc" : "release";
		var plan = BuildPlanner.nativeRuntime(environment, preset),
			execution = PlanLowerer.lower(plan,
				new LoweringContext(environment, {cmakePreset: preset, vmOnly: vmOnly})),
			result = new Executor(environment, 1).execute(execution);
		return result.exitCode;
	}

	static function bootstrap(selfOnly:Bool):Int {
		// The VM alone: the CLI is built with the checked-in compiler, which may be the one too old for the sources.
		var nativeStatus = buildNative(currentEnvironment(), null, true);
		if (nativeStatus != 0)
			return nativeStatus;
		configureRuntimeLibraryPath();
		var outputDirectory = path(["out", "bootstrap"]);
		if (!FileSystem.exists(outputDirectory))
			FileSystem.createDirectory(outputDirectory);
		var sources = sourceManifest();
		var sourcesFile = path(["out", "bootstrap", "compiler-sources.txt"]);
		File.saveContent(sourcesFile, sources.join("\n") + "\n");
		var checked = path(["bootstrap", "compiler.hl"]);
		var self = path(["out", "bootstrap", "compiler-self.hl"]);
		if (selfOnly) {
			var status = compileWith(checked, self, sourcesFile);
			if (status != 0)
				return status;
			if (!identical(checked, self) || !identical(checked + ".functions", self + ".functions")) {
				Sys.stderr().writeString("Self-hosted compiler output differs from the checked-in compiler\n");
				return 1;
			}
			Sys.println("PASS: checked-in compiler rebuilt itself identically");
			return 0;
		}

		// The checked-in compiler builds the next one while it still can, so no stock Haxe takes part. It cannot once it no longer
		// loads on the runtime, or once the standard library needs a newer compiler; then stock Haxe builds the seed.
		if (converge(checked, sourcesFile, checked) == 0)
			return 0;
		Sys.println("note: the checked-in compiler does not reach a fixed point from these sources; seeding with stock Haxe");
		var stockSeed = path(["out", "bootstrap", "compiler-stock-seed.hl"]);
		var status = run(haxe(), [
			"--cwd",
			root(),
			"common.hxml",
			"--hl",
			stockSeed,
			"--main",
			"compiler.driver.CompilerMain"
		]);
		if (status != 0)
			return status;
		var seed = path(["out", "bootstrap", "compiler-seed.hl"]);
		status = compileWith(stockSeed, seed, sourcesFile);
		return status != 0 ? status : converge(seed, sourcesFile, checked);
	}

	/**
	 * Builds the compiler's sources with `seed`, then each build with the one before, until two in a row are identical, and
	 * copies that fixed point to `checked`.
	 */
	static function converge(seed:String, sourcesFile:String, checked:String):Int {
		var compiler = seed;
		for (stage in 1...9) {
			var output = path(["out", "bootstrap", 'compiler-stage-$stage.hl']);
			var status = compileWith(compiler, output, sourcesFile);
			if (status != 0)
				return status;
			if (identical(compiler, output) && identical(compiler + ".functions", output + ".functions")) {
				if (compiler != checked) {
					File.copy(output, checked);
					File.copy(output + ".functions", checked + ".functions");
				}
				Sys.println('PASS: bootstrap stages converged after $stage self-host stages');
				return 0;
			}
			compiler = output;
		}
		Sys.stderr().writeString("Bootstrap stages did not converge within the stage limit\n");
		return 1;
	}

	static function test(arguments:Array<String>):Int {
		var jobs = arguments.length == 0 ? "4" : arguments[0];
		var nativeStatus = native([]);
		if (nativeStatus != 0)
			return nativeStatus;
		configureRuntimeLibraryPath();
		// Program cases compile with the compiler prebuilt to bytecode, as scripts/test-driver.sh gives them: interpreting the
		// whole compiler with `haxe --run` for every one of them did not finish within the Windows job's hour.
		var artifacts = new ToolArtifacts(root()), prebuilt = Sys.getEnv("HAXEON_COMPILER_SERVER_HL");
		if (prebuilt == null || prebuilt == "")
			Sys.putEnv("HAXEON_COMPILER_SERVER_HL", artifacts.resolve({
				main: "cli.CompilerServer",
				classPaths: [],
				defines: []
			}));
		// `src` gives the driver the compile server's wire format (compiler.driver.CompilerServerProtocol), which it speaks.
		var driver = artifacts.resolve({
			main: "driver.TestDriver",
			classPaths: ["tests"],
			defines: []
		});
		return run(hashlink(), [driver, "--root", root(), "--jobs", jobs].concat(arguments.slice(1)));
	}

	static function doctor():Int {
		var failed = false;
		for (tool in ["git", "cmake", "ninja"]) {
			var status = run(tool, ["--version"], false);
			Sys.println('${status == 0 ? "ok" : "missing"}: $tool');
			failed = failed || status != 0;
		}
		Sys.println('${FileSystem.exists(haxe()) ? "ok" : "missing"}: pinned Haxe');
		return failed || !FileSystem.exists(haxe()) ? 1 : 0;
	}

	static function compileWith(compiler:String, output:String, sourcesFile:String):Int {
		var status = run(hashlink(), [compiler].concat(compilerArguments(output, sourcesFile)));
		if (status != 0)
			Sys.stderr().writeString('HashLink compiler failed ($status): $compiler -> $output\n');
		return status;
	}

	static function compilerArguments(output:String, sourcesFile:String):Array<String>
		return [
			'--output=$output',
			'--build-mode=${ToolArtifacts.BUILD_MODE}',
			"--entry=compiler.driver.CompilerMain",
			"--root=src",
			"--root=stdlib",
			'--sources-file=$sourcesFile'
		];

	static function sourceManifest():Array<String> {
		var result = [];
		for (directory in ["src", "lib", "stdlib"])
			collectSources(path([directory]), result);
		result.sort(Reflect.compare);
		return result;
	}

	static function collectSources(directory:String, result:Array<String>):Void {
		var entries = FileSystem.readDirectory(directory);
		entries.sort(Reflect.compare);
		for (entry in entries) {
			var absolute = Path.join([directory, entry]);
			if (FileSystem.isDirectory(absolute))
				collectSources(absolute, result);
			else if (StringTools.endsWith(entry, ".hx"))
				result.push(Path.normalize(absolute).substr(Path.normalize(root()).length + 1));
		}
	}

	static function identical(left:String, right:String):Bool
		return FileSystem.exists(left) && FileSystem.exists(right)
			&& File.getBytes(left).compare(File.getBytes(right)) == 0;

	/** The test libraries the driver's programs load into the VM by name are in out/. */
	static function configureRuntimeLibraryPath():Void {
		var directories = [path(["out"])];
		Sys.putEnv("HAXEON_SDK", Sdk.ofCheckout(root()));
		var variable = Sys.systemName() == "Windows"
			? "PATH" : (Sys.systemName() == "Mac" ? "DYLD_LIBRARY_PATH" : "LD_LIBRARY_PATH");
		var existing = Sys.getEnv(variable);
		if (existing != null && existing != "")
			directories.push(existing);
		Sys.putEnv(variable, directories.join(Sys.systemName() == "Windows" ? ";" : ":"));
	}

	static function haxe():String
		return path([".tools", "haxe", "haxe" + executableSuffix()]);

	static function hashlink():String
		return HashLinkPath.executable(Sdk.ofCheckout(root()));

	static function executableSuffix():String
		return Sys.systemName() == "Windows" ? ".exe" : "";

	/** `parts` joined below the repository root. */
	static function path(parts:Array<String>):String
		return Path.join([root()].concat(parts));

	static function run(command:String, arguments:Array<String>, inherit:Bool = true):Int {
		if (!inherit)
			try {
				return ProcessRunner.run(command, arguments, root(), new Map(), false);
			} catch (_:haxe.Exception) {
				return 127;
			}
		try {
			processActionNumber++;
			var action = new ExecutionAction(new ActionId('build-command-$processActionNumber'), [], [], [],
				'$command ${arguments.join(" ")}',
				Process(command, arguments, root(), new Map())),
				result = new Executor(currentEnvironment(), 1).execute(new ExecutionPlan([action]));
			return result.exitCode;
		} catch (_:haxe.Exception) {
			return 127;
		}
	}

	static function root():String
		return currentEnvironment().projectRoot;

	static function usage(status:Int = 0):Int {
		Sys.println("Usage: haxe common.hxml --run cli.dev.BuildMain <command>");
		Sys.println("  native [preset]  Configure and build HashLink and the runtime");
		Sys.println("  bootstrap        Rebuild the checked-in compiler through convergence");
		Sys.println("  bootstrap-self   Verify the checked-in compiler rebuilds identically");
		Sys.println("  test [jobs] [--suite NAMES] [--test REGEX] [--list]  Run the test driver, or the cases selected");
		Sys.println("  doctor           Check required build tools");
		return status;
	}
}

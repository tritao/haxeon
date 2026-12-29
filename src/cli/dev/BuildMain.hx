package cli.dev;

import platform.Console;
import platform.HostSystem;
import platform.HostFiles;
import std.process.Environment;
import build.BuildEnvironment;
import build.BuildPlanner;
import build.HashLinkPath;
import build.LoweringContext;
import build.PlanLowerer;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionKind;
import build.execution.ExecutionPlan;
import build.execution.Executor;
import compiler.core.Paths;
import platform.ProcessRunner;
import project.Sdk;

/** Cross-platform entry point for Haxeon's build and bootstrap workflow. */
class BuildMain {
	static var environment:Null<BuildEnvironment> = null;
	static var processActionNumber = 0;

	static function currentEnvironment():BuildEnvironment {
		var current = environment;
		if (current == null)
			throw new Exception("Build environment is not initialized");
		return current;
	}

	public static function main():Void {
		environment = BuildEnvironment.fromCurrentDirectory("out");
		var arguments = Environment.arguments();
		var command = arguments.length == 0 ? "help" : arguments.shift();
		var status = switch command {
			case "native": native(arguments);
			case "bootstrap": bootstrap(false);
			case "bootstrap-self": bootstrap(true);
			case "test": test(arguments);
			case "doctor": doctor();
			case "help", "--help", "-h": usage();
			case _:
				Console.writeError('Unknown command: $command\n');
				usage(2);
		};
		Environment.exit(status);
	}

	static function native(arguments:Array<String>):Int
		return buildNative(currentEnvironment(), arguments.length == 0 ? null : arguments[0]);

	/**
	 * The CMake build of the VM, `preset` or the host's default, with the programs it runs unless `vmOnly`. The VM is
	 * published by rename, never written in place, so a process running it, this one included, can rebuild it.
	 */
	public static function buildNative(environment:BuildEnvironment, ?preset:String, vmOnly:Bool = false):Int {
		if (preset == null)
			preset = HostSystem.isWindows() ? "windows-msvc" : "release";
		var plan = BuildPlanner.nativeRuntime(environment, preset),
			execution = PlanLowerer.lower(plan,
				new LoweringContext(environment, {cmakePreset: preset, vmOnly: vmOnly})),
			result = new Executor(environment, 1).execute(execution);
		return result.exitCode;
	}

	/**
	 * Refreshes the checked-in compiler, or with `selfOnly` checks that it rebuilds itself: `cmake/haxeon-bootstrap.cmake`, which
	 * `scripts/bootstrap-compiler.sh` runs too, after a build of the VM.
	 */
	public static function bootstrap(selfOnly:Bool, ?home:String):Int {
		if (home != null)
			environment = new BuildEnvironment(home, Paths.join([home, "out"]));
		// The VM alone: the CLI is built with the checked-in compiler, which may be the one too old for the sources.
		var nativeStatus = buildNative(currentEnvironment(), null, true);
		if (nativeStatus != 0)
			return nativeStatus;
		configureRuntimeLibraryPath();
		var arguments = ['-DHL=${hashlink()}'];
		if (selfOnly)
			arguments.push("-DSELF=ON");
		return run("cmake", arguments.concat(["-P", path(["cmake", "haxeon-bootstrap.cmake"])]));
	}

	static function test(arguments:Array<String>):Int {
		var jobs = arguments.length == 0 ? "4" : arguments[0];
		var nativeStatus = native([]);
		if (nativeStatus != 0)
			return nativeStatus;
		// The scripts the cases run must not build the tree again: run beside each other, their CMake reconfigures collide.
		Environment.setVariable("HAXEON_NATIVE_READY", "1");
		configureRuntimeLibraryPath();
		// Program cases compile in compile servers prebuilt to bytecode, as scripts/test-driver.sh gives them:
		// the compiler's own start for every one of them would dominate the run.
		var artifacts = new ToolArtifacts(root()), prebuilt = Environment.variable("HAXEON_COMPILER_SERVER_HL");
		if (prebuilt == null || prebuilt == "")
			Environment.setVariable("HAXEON_COMPILER_SERVER_HL", artifacts.resolve({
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
			println('${status == 0 ? "ok" : "missing"}: $tool');
			failed = failed || status != 0;
		}
		var stage0Ok = HostFiles.exists(path(["bootstrap", "compiler.hl"]))
			|| HostFiles.exists(path(["bootstrap", "stage0.txt"]));
		println('${stage0Ok ? "ok" : "missing"}: stage0 bootstrap seed');
		println('${HostFiles.exists(haxe()) ? "ok" : "optional (missing)"}: pinned stock Haxe (differential tests, benchmarks)');
		return failed || !stage0Ok ? 1 : 0;
	}

	/** The test libraries the driver's programs load into the VM by name are in out/. */
	static function configureRuntimeLibraryPath():Void {
		var directories = [path(["out"])];
		Environment.setVariable("HAXEON_SDK", Sdk.ofCheckout(root()));
		var variable = HostSystem.isWindows()
			? "PATH" : (HostSystem.isMac() ? "DYLD_LIBRARY_PATH" : "LD_LIBRARY_PATH");
		var existing = Environment.variable(variable);
		if (existing != null && existing != "")
			directories.push(existing);
		Environment.setVariable(variable, directories.join(HostSystem.isWindows() ? ";" : ":"));
	}

	static function haxe():String
		return path([".tools", "haxe", "haxe" + executableSuffix()]);

	static function hashlink():String
		return HashLinkPath.executable(Sdk.ofCheckout(root()));

	static function executableSuffix():String
		return HostSystem.isWindows() ? ".exe" : "";

	/** `parts` joined below the repository root. */
	static function path(parts:Array<String>):String
		return Paths.join([root()].concat(parts));

	static function run(command:String, arguments:Array<String>, inherit:Bool = true):Int {
		if (!inherit)
			try {
				return ProcessRunner.run(command, arguments, root(), new Map(), false);
			} catch (_:Exception) {
				return 127;
			}
		try {
			processActionNumber++;
			var action = new ExecutionAction(new ActionId('build-command-$processActionNumber'), [], [], [],
				'$command ${arguments.join(" ")}',
				Process(command, arguments, root(), new Map())),
				result = new Executor(currentEnvironment(), 1).execute(new ExecutionPlan([action]));
			return result.exitCode;
		} catch (_:Exception) {
			return 127;
		}
	}

	static function root():String
		return currentEnvironment().projectRoot;

	static function usage(status:Int = 0):Int {
		println("Usage: haxeon dev run cli.dev.BuildMain <command>");
		println("  native [preset]  Configure and build HashLink and the runtime");
		println("  bootstrap        Rebuild the checked-in compiler through convergence");
		println("  bootstrap-self   Verify the checked-in compiler rebuilds identically");
		println("  test [jobs] [--suite NAMES] [--test REGEX] [--list]  Run the test driver, or the cases selected");
		println("  doctor           Check required build tools");
		return status;
	}
}

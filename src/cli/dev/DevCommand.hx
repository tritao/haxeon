package cli.dev;

import cli.dev.SuiteManifest.SuiteFilter;
import cli.dev.ToolArtifacts.ToolRequest;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.Console;
import project.Sdk;
import runtime.NumberText;
import std.process.Environment;

/**
 * `haxeon dev`: commands for working on this checkout itself, not on a project.
 *
 *   haxeon dev tool-path [--cp DIR]... [--define NAME[=VALUE]]... MAIN
 *       Print the path of a HashLink build of the entry point MAIN, built with the checked-in compiler and cached by content
 *       (ToolArtifacts).
 *       Build diagnostics go to stderr; stdout is only the path.
 *
 *   haxeon dev tool-build-mode
 *       Print the build mode tool artifacts are built in (ToolArtifacts.BUILD_MODE), for scripts that build them.
 *
 *   haxeon dev run [--cp DIR]... [--define NAME[=VALUE]]... MAIN [arguments]
 *       Run that build of MAIN on this checkout's VM with the arguments and the caller's streams and directory.
 *
 *   haxeon dev format [--check] [--changed]
 *       Format the Haxe sources of the checkout, or check them (FormatCommand); the format-check suite and the pre-push hook run it.
 *
 *   haxeon dev test quick|wave|ci|full [--jobs N] [--gate] [--only NAME,...] [--exclude NAME,...] [--shard NAME,...]
 *       [--exclude-shard NAME,...] [--list]
 *       Run a mode of tests/suites.txt (SuiteRunner), or the suites and shards of it the options leave, 16 jobs by default and 4
 *       with --gate. scripts/test.sh runs it.
 *
 *   haxeon dev native [preset]
 *       Build the VM: HashLink with the Haxeon runtime compiled in (cli.dev.BuildMain.buildNative).
 *
 *   haxeon dev test-driver [jobs] [--suite NAMES] [--test REGEX] [--list]
 *       Run the test driver on private copies of the VM and runtime (TestDriverCommand). scripts/test-driver.sh runs it.
 *
 *   haxeon dev bootstrap [--self]
 *       Refresh bootstrap/compiler.hl and bootstrap/stage0.txt, or check that it rebuilds itself identically (cli.dev.BuildMain).
 *
 *   haxeon dev aot [--toolchain=NAME] [--no-publish]
 *       Build the CLI and the compiler ahead of time to C, one executable, and publish it beside the VM, where the haxeon
 *       command and the CLI run it while it is current (build.AotCompiler, AotBuild): what a release ships prebuilt.
 *       --no-publish leaves it in out/aot.
 *
 *   haxeon dev aot --entry=NAME --output=PATH [--release|--development|--optimized-debug] [--exports] [--toolchain=NAME] [--root=DIR]...
 *       [compiler arguments...] [sources...]
 *       Compile a program ahead of time into the executable PATH (AotProgram).
 *
 *   haxeon dev package [--output=DIR] [--version=VERSION] [--no-archive] [--no-stdlib-cache]
 *       Stage this checkout's release for this platform and archive it (ReleasePackage, docs/DEVELOPMENT.md, Releases).
 *
 *   haxeon dev build-stdlib-cache [--output=DIR] [--target=TARGET[,...]] [--all-targets] [--build-mode=MODE[,...]]
 *       Prebuild a read-only stdlib unit cache in DIR (default: <sdk>/unit-cache) for cold project builds (StdlibStoreBuild).
 *
 *   haxeon dev check-tests
 *       Fail on a test file under tests/ or a package's tests/ that no suite, test driver case or workflow runs
 *       (TestRegistration).
 *
 *   haxeon dev check-host-bindings
 *       Fail on a native binding or a HashLink type outside stdlib/ (and the tests of the VM and the
 *       bindings themselves): the host is reached through std (HostBindings).
 */
class DevCommand {
	/** Runs the command in `arguments` on the checkout the SDK at `sdk` was built from. */
	public static function run(arguments:Array<String>, sdk:String):Int {
		var command = arguments.length == 0 ? "" : arguments.shift();
		var home = Sdk.source(sdk);
		if (home == null)
			throw new compiler.core.UsageError('haxeon dev is for working on Haxeon itself and runs only in a checkout of its sources '
				+ '(scripts/haxeon, or the checkout\'s out/sdk/bin/haxeon); this Haxeon ($sdk) is a release');
		return switch command {
			case "tool-path": toolPath(arguments, home);
			case "tool-build-mode":
				println(ToolArtifacts.BUILD_MODE);
				0;
			case "run": runEntry(arguments, home);
			case "test": test(arguments, home);
			case "format": FormatCommand.run(arguments, home);
			case "check-tests": TestRegistration.run(arguments, home);
			case "check-host-bindings": HostBindings.run(arguments, home);
			case "test-driver": TestDriverCommand.run(arguments, home);
			case "native": native(arguments, home);
			case "bootstrap": bootstrap(arguments, home);
			case "aot": AotProgram.requested(arguments)
				? AotProgram.run(arguments, home, sdk) : AotBuild.run(arguments, home);
			case "package": ReleasePackage.run(arguments, home);
			case "build-stdlib-cache", "build-stdlib-store": StdlibStoreBuild.run(arguments, home);
			case "help", "--help", "-h", "": usage(command == "" ? 2 : 0);
			case _:
				Console.writeError('Unknown dev command: $command\n');
				usage(2);
		};
	}

	static function toolPath(arguments:Array<String>, home:String):Int {
		var request = toolRequest(arguments, "tool-path");
		if (request == null)
			return usage(2);
		if (arguments.length != 0)
			throw new InternalError("tool-path takes one main class");
		println(new ToolArtifacts(home).resolve(request));
		return 0;
	}

	/** `haxeon dev run [--cp DIR]... [--define NAME[=VALUE]]... MAIN [arguments]`: run an entry point of this checkout. */
	static function runEntry(arguments:Array<String>, home:String):Int {
		var request = toolRequest(arguments, "run");
		return request == null ? usage(2) : new ToolArtifacts(home).run(request, arguments);
	}

	/** Reads the options and the main class from the front of `arguments`, leaving what follows the main class in it. */
	static function toolRequest(arguments:Array<String>, command:String):Null<ToolRequest> {
		var classPaths:Array<String> = [], defines:Array<String> = [];
		while (arguments.length > 0) {
			var argument = arguments.shift();
			if (argument == null)
				continue;
			switch argument {
				case "--cp" | "--define":
					if (arguments.length == 0)
						throw new InternalError('Option "$argument" takes a value');
					var value = arguments.shift();
					if (value == null)
						throw new InternalError('Option "$argument" takes a value');
					(argument == "--cp" ? classPaths : defines).push(value);
				case _ if (argument.startsWith("-")):
					throw new InternalError('Unknown $command option: $argument');
				case _:
					return {main: argument, classPaths: classPaths, defines: defines};
			}
		}
		return null;
	}

	static function test(arguments:Array<String>, home:String):Int {
		var mode:Null<String> = null,
			jobs = NumberText.parseIntPrefix(Environment.variable("TEST_JOBS") ?? ""),
			gate = false,
			list = false,
			only:Array<String> = [],
			exclude:Array<String> = [],
			shards:Array<String> = [],
			excludeShards:Array<String> = [],
			index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			switch argument {
				case "--gate":
					gate = true;
				case "--list":
					list = true;
				case "--jobs" | "--only" | "--exclude" | "--shard" | "--exclude-shard":
					if (index >= arguments.length)
						throw new InternalError('Option "$argument" takes a value');
					var value = arguments[index++];
					var names = value.split(",").filter(name -> name != "");
					switch argument {
						case "--jobs":
							jobs = NumberText.parseIntPrefix(value);
							if (jobs == null || jobs < 1)
								throw new InternalError("--jobs takes a whole number of at least 1");
						case "--only":
							only = only.concat(names);
						case "--exclude":
							exclude = exclude.concat(names);
						case "--shard":
							shards = shards.concat(names);
						case _:
							excludeShards = excludeShards.concat(names);
					}
				case _ if (argument.startsWith("-")):
					throw new InternalError('Unknown test option: $argument');
				case _:
					if (mode != null)
						throw new InternalError("test takes one mode");
					mode = argument;
			}
		}
		if (mode == null || SuiteManifest.MODES.indexOf(mode) < 0)
			return usage(2);
		var selectedMode:String = mode;
		var filter:SuiteFilter = {
			only: only,
			exclude: exclude,
			shards: shards,
			excludeShards: excludeShards
		};
		if (list)
			return SuiteRunner.list(home, selectedMode, filter);
		return SuiteRunner.run(home, {
			mode: selectedMode,
			jobs: jobs == null || jobs < 1 ? (gate ? 4 : 16) : jobs,
			gate: gate,
			filter: filter
		});
	}

	/** The CMake build of the VM. It publishes the VM by rename, so the process running this command can rebuild it. */
	static function native(arguments:Array<String>, home:String):Int {
		if (arguments.length > 1)
			throw new InternalError("native takes at most a preset");
		var environment = new build.BuildEnvironment(home, Paths.join([home, "out"]));
		return BuildMain.buildNative(environment, arguments.length == 1 ? arguments[0] : null);
	}

	/** Self-hosts the compiler from bootstrap/compiler.hl (and updates bootstrap/stage0.txt). */
	static function bootstrap(arguments:Array<String>, home:String):Int {
		if (arguments.length > 1 || (arguments.length == 1 && arguments[0] != "--self"))
			throw new InternalError("bootstrap takes only --self");
		return BuildMain.bootstrap(arguments.length == 1, home);
	}

	/** The overview and each command's help share the same usage and descriptions. */
	static final HELP = [
		{
			usage: "tool-path [--cp DIR]... [--define NAME[=VALUE]]... MAIN",
			summary: "Print the path of a cached HashLink build of the entry point MAIN (built with the checked-in compiler)"
		},
		{
			usage: "tool-build-mode",
			summary: "Print the build mode tool artifacts are built in (the checked-in bootstrap's)"
		},
		{
			usage: "run [--cp DIR]... [--define NAME[=VALUE]]... MAIN [arguments]",
			summary: "Run that build of MAIN with the arguments (the benchmarks: run --cp benchmarks BenchmarkMain)"
		},
		{
			usage: "format [--check] [--changed]",
			summary: "Format the checkout's Haxe sources, or check them; --changed: only files that differ from origin/main"
		},
		{
			usage: "test quick|wave|ci|full [--jobs N] [--gate] [--only|--exclude NAME,...] [--shard|--exclude-shard NAME,...] [--list]",
			summary: "Run a mode of tests/suites.txt, or some of its suites or shards; --gate writes a report to out/gate (default jobs: TEST_JOBS, else 16)"
		},
		{
			usage: "native [preset]",
			summary: "Build the VM (HashLink with the Haxeon runtime compiled in); release, or windows-msvc on Windows"
		},
		{
			usage: "test-driver [jobs] [--suite NAMES] [--test REGEX] [--list]",
			summary: "Run the test driver, or the cases selected (suites: compiler, programs, runtime, tooling; default jobs: 4)"
		},
		{
			usage: "bootstrap [--self]",
			summary: "Refresh bootstrap/compiler.hl from the sources; --self: check that it rebuilds itself identically"
		},
		{
			usage: "aot [--toolchain=NAME] [--no-publish]",
			summary: "Build the CLI and the compiler to C (default toolchain: the hlc SDK's target's) and publish them beside the VM"
				+ "; --no-publish: leave the executable in out/aot"
				+ ". With --entry=NAME --output=PATH (--release|--development|--optimized-debug, --exports, --root=DIR, sources...): compile a program"
				+ " ahead of time into the executable PATH"
		},
		{
			usage: "package [--output=DIR] [--version=VERSION] [--no-archive] [--no-stdlib-cache]",
			summary: "Stage this platform's release in DIR (default out/release) with a prebuilt stdlib cache and archive it"
		},
		{
			usage: "build-stdlib-cache [--output=DIR] [--target=TARGET[,...]] [--all-targets] [--build-mode=MODE[,...]]",
			summary: "Prebuild a read-only stdlib unit cache in DIR (default <sdk>/unit-cache; default target=hl, both build modes)"
		},
		{
			usage: "check-tests",
			summary: "Fail on a test file under tests/ or a package's tests/ that no suite, test driver case or workflow runs"
		},
		{
			usage: "check-host-bindings",
			summary: "Fail on a native binding or a HashLink type outside stdlib/ (and the tests of the VM and bindings)"
		},
	];

	public static function help(?command:String):Null<String> {
		if (command == null || command == "help")
			return "Usage: haxeon dev <command>   (commands for working on a Haxeon checkout)\n"
				+ [for (item in HELP) "  " + item.usage + "\n      " + item.summary].join("\n");
		for (item in HELP)
			if (item.usage.split(" ")[0] == command)
				return "Usage: haxeon dev " + item.usage + "\n" + item.summary;
		return null;
	}

	static function usage(status:Int):Int {
		if (status == 0)
			Console.write(help() + "\n");
		else
			Console.writeError(help() + "\n");
		return status;
	}
}

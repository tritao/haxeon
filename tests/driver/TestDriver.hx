package driver;

import compiler.core.Paths;
import driver.TestCatalog;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.NumberText;
import runtime.SystemRandom;
import std.Exception;
import std.fs.Files;
import std.process.Environment;
import std.regex.Regex;
import std.time.Clock;

private typedef DriverOptions = {
	var root:String;
	var suites:Array<String>;
	var filter:Null<Regex>;
	var listOnly:Bool;
	var jobs:Int;

	/** `--check-reuse`: every program is also rebuilt warm, and every compile checks what it reuses (`CompileOptions.checkReuse`). */
	var checkReuse:Bool;

	/** `--check-isolation`: every program's live build, the only one of the run, must compile in the shared compile server exactly as in one of its own. */
	var checkIsolation:Bool;

	/** `--release`: the plain builds are release builds, and the only ones. */
	var release:Bool;

	/** `--fresh-mains`: every test main runs in a process of its own. */
	var freshMains:Bool;
}

class TestDriver {
	static function main():Void {
		var previous = Environment.variable("TMPDIR"),
			temporary = createTemporaryDirectory();
		Environment.setVariable("TMPDIR", temporary);
		var status:Int;
		try
			status = run()
		catch (error:Exception) {
			removeTemporaryDirectory(temporary);
			Environment.setVariable("TMPDIR", previous == null ? "" : previous);
			throw error;
		}
		removeTemporaryDirectory(temporary);
		Environment.setVariable("TMPDIR", previous == null ? "" : previous);
		// Sys.exit does not flush, and on Windows CI stdout is a pipe: without this a failing run printed nothing past the
		// named cases, not even which case failed.
		Console.flush();
		Console.flushError();
		if (status != 0)
			Environment.exit(status);
	}

	/** The test mains the selected cases run. */
	static function selectedMains(options:DriverOptions, namedCases:Array<NamedCase>,
			executableCases:Array<ExecutableCase>):Array<String> {
		var mains = [for (entry in namedCases) if (matches(options, entry.suite, entry.name)) entry.name];
		for (test in executableCases)
			if (matches(options, test.suite, test.name))
				switch test.compile {
					case Generator(main, _) | Program(main): mains.push(main);
				}
		for (test in TestCatalog.customCases())
			if (matches(options, test.suite, test.name))
				mains.push(TestRunner.SOURCE_LOCATION_MAIN);
		return mains;
	}

	static function run():Int {
		var options = parseOptions(Environment.arguments());
		var runner = new TestRunner(options.root);
		runner.checkReuse = options.checkReuse;
		runner.checkIsolation = options.checkIsolation;
		runner.release = options.release;
		runner.freshMains = options.freshMains;
		var failures = 0;
		var selected = 0;
		var phaseStarted = Clock.unixTime();

		var namedCases = TestCatalog.namedCases(), executableCases = TestCatalog.executableCases();
		if (!options.listOnly) {
			runner.buildMains(selectedMains(options, namedCases, executableCases), options.jobs);
			printTiming("test mains build", phaseStarted);
			phaseStarted = Clock.unixTime();
		}
		for (entry in namedCases) {
			if (!matches(options, entry.suite, entry.name))
				continue;
			selected++;
			if (options.listOnly)
				println('${entry.suite}\t${entry.name}');
		}
		if (!options.listOnly) {
			failures += runner.runNamedMains(namedCases.filter(entry -> matches(options, entry.suite, entry.name)),
				options.jobs);
			printTiming("named cases", phaseStarted);
		}

		phaseStarted = Clock.unixTime();
		for (test in executableCases) {
			if (!matches(options, test.suite, test.name))
				continue;
			selected++;
			if (options.listOnly)
				println('${test.suite}\t${test.name}');
		}
		if (!options.listOnly) {
			var selectedExecutableCases = executableCases.filter(test -> matches(options, test.suite, test.name));
			failures += runner.runExecutables(selectedExecutableCases, options.jobs);
			runner.closeMainWorkers();
			printTiming("executable cases", phaseStarted);
		}

		phaseStarted = Clock.unixTime();
		var programs = [];
		for (test in TestCatalog.loadPrograms(options.root)) {
			if (!matches(options, "programs", test.name))
				continue;
			selected++;
			if (options.listOnly)
				println('programs\t${test.name}');
			else
				programs.push(test);
		}
		if (!options.listOnly) {
			failures += runner.runPrograms(programs, options.jobs);
			printTiming("program cases", phaseStarted);
		}

		phaseStarted = Clock.unixTime();
		var wasmOnly = [];
		for (program in TestCatalog.loadWasmOnlyPrograms(options.root))
			if (matches(options, "programs", program.name)) {
				selected++;
				if (options.listOnly)
					println('programs\t${program.name}');
				else
					wasmOnly.push(program);
			}
		if (!options.listOnly) {
			failures += runner.compileWasmOnlyPrograms(wasmOnly, options.jobs);
			printTiming("Wasm-only program compiles", phaseStarted);
		}

		phaseStarted = Clock.unixTime();
		for (test in TestCatalog.customCases()) {
			if (!matches(options, test.suite, test.name))
				continue;
			selected++;
			if (options.listOnly)
				println('${test.suite}\t${test.name}');
			else if (!runner.runSourceLocation())
				failures++;
		}
		if (!options.listOnly)
			printTiming("custom cases", phaseStarted);

		if (selected == 0)
			throw new Exception("No tests matched the requested suite and filter");
		if (options.listOnly)
			return 0;
		println('Test driver: ${selected - failures} passed, $failures failed, $selected total');
		return failures == 0 ? 0 : 1;
	}

	/** Every driver run owns its scratch directory, including direct Windows invocations. */
	static function createTemporaryDirectory():String {
		var parent = TestPaths.tempRoot();
		if (!HostFiles.exists(parent) || !HostFiles.isDirectory(parent))
			throw new Exception("No system temporary directory was found");
		for (_ in 0...100) {
			var path = Paths.join([
				parent,
				'haxeon-test-${SystemRandom.next(1000000000)}-${SystemRandom.next(1000000000)}'
			]);
			// mkdir must claim the name atomically; another driver may choose the same name.
			var status = HostSystem.systemName() == "Windows" ? ProcessStatus.run("cmd",
				["/c", "mkdir", path]) : ProcessStatus.run("mkdir", [path]);
			if (status == 0)
				return path;
		}
		throw new Exception("Cannot create a unique test temporary directory");
	}

	static function removeTemporaryDirectory(path:String):Void {
		// Native recursive deletion removes links themselves, never their targets.
		var status = HostSystem.systemName() == "Windows" ? ProcessStatus.run("cmd",
			["/c", "rmdir", "/s", "/q", path]) : ProcessStatus.run("rm", [
				"-rf",
				"--",
				path
			]);
		if (status != 0)
			throw new Exception('Cannot remove test temporary directory "$path"');
	}

	static function printTiming(phase:String, started:Float):Void {
		println('TIMING: test-driver $phase: ${Math.trunc((Clock.unixTime() - started) * 1000)}ms');
	}

	static function matches(options:DriverOptions, suite:String, name:String):Bool {
		if (options.suites.indexOf("all") == -1 && options.suites.indexOf(suite) == -1)
			return false;
		return options.filter == null || options.filter.isMatch(name);
	}

	static function parseOptions(args:Array<String>):DriverOptions {
		var root = Files.workingDirectory().toString();
		var suites = ["all"];
		var filter:Null<Regex> = null;
		var listOnly = false;
		var checkReuse = false, checkIsolation = false, release = false, freshMains = false;
		var jobs = 1;
		var index = 0;
		while (index < args.length) {
			switch args[index++] {
				case "--root":
					if (index == args.length)
						throw new Exception("--root requires a path");
					root = args[index++];
				case "--suite":
					if (index == args.length)
						throw new Exception("--suite requires a name");
					suites = args[index++].split(",");
				case "--test":
					if (index == args.length)
						throw new Exception("--test requires a regular expression");
					filter = Regex.compile("(?i)" + args[index++]).unwrap();
				case "--list":
					listOnly = true;
				case "--check-reuse":
					checkReuse = true;
				case "--check-isolation":
					checkIsolation = true;
				case "--release":
					release = true;
				case "--fresh-mains":
					freshMains = true;
				case "--jobs":
					if (index == args.length)
						throw new Exception("--jobs requires a positive integer");
					var parsed:Null<Int> = NumberText.parseIntPrefix(args[index++]);
					if (parsed == null || parsed < 1)
						throw new Exception("--jobs requires a positive integer");
					jobs = parsed;
				case argument:
					throw new Exception('Unknown test driver argument: $argument');
			}
		}
		return {
			root: HostFiles.fullPath(root),
			suites: suites,
			filter: filter,
			listOnly: listOnly,
			jobs: jobs,
			checkReuse: checkReuse,
			checkIsolation: checkIsolation,
			release: release,
			freshMains: freshMains
		};
	}
}

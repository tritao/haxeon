package driver;

import driver.TestCatalog;
import sys.FileSystem;

private typedef DriverOptions = {
	var root:String;
	var suites:Array<String>;
	var filter:Null<EReg>;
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
		var previous = Sys.getEnv("TMPDIR"),
			temporary = createTemporaryDirectory();
		Sys.putEnv("TMPDIR", temporary);
		var status:Int;
		try
			status = run()
		catch (error:haxe.Exception) {
			removeTemporaryDirectory(temporary);
			Sys.putEnv("TMPDIR", previous == null ? "" : previous);
			throw error;
		}
		removeTemporaryDirectory(temporary);
		Sys.putEnv("TMPDIR", previous == null ? "" : previous);
		// Sys.exit does not flush, and on Windows CI stdout is a pipe: without this a failing run printed nothing past the
		// named cases, not even which case failed.
		Sys.stdout().flush();
		Sys.stderr().flush();
		if (status != 0)
			Sys.exit(status);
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
		var options = parseOptions(Sys.args());
		var runner = new TestRunner(options.root);
		runner.checkReuse = options.checkReuse;
		runner.checkIsolation = options.checkIsolation;
		runner.release = options.release;
		runner.freshMains = options.freshMains;
		var failures = 0;
		var selected = 0;
		var phaseStarted = Sys.time();

		var namedCases = TestCatalog.namedCases(), executableCases = TestCatalog.executableCases();
		if (!options.listOnly) {
			runner.buildMains(selectedMains(options, namedCases, executableCases), options.jobs);
			printTiming("test mains build", phaseStarted);
			phaseStarted = Sys.time();
		}
		for (entry in namedCases) {
			if (!matches(options, entry.suite, entry.name))
				continue;
			selected++;
			if (options.listOnly)
				Sys.println('${entry.suite}\t${entry.name}');
		}
		if (!options.listOnly) {
			failures += runner.runNamedMains(namedCases.filter(entry -> matches(options, entry.suite, entry.name)),
				options.jobs);
			printTiming("named cases", phaseStarted);
		}

		phaseStarted = Sys.time();
		for (test in executableCases) {
			if (!matches(options, test.suite, test.name))
				continue;
			selected++;
			if (options.listOnly)
				Sys.println('${test.suite}\t${test.name}');
		}
		if (!options.listOnly) {
			var selectedExecutableCases = executableCases.filter(test -> matches(options, test.suite, test.name));
			failures += runner.runExecutables(selectedExecutableCases, options.jobs);
			runner.closeMainWorkers();
			printTiming("executable cases", phaseStarted);
		}

		phaseStarted = Sys.time();
		var programs = [];
		for (test in TestCatalog.loadPrograms(options.root)) {
			if (!matches(options, "programs", test.name))
				continue;
			selected++;
			if (options.listOnly)
				Sys.println('programs\t${test.name}');
			else
				programs.push(test);
		}
		if (!options.listOnly) {
			failures += runner.runPrograms(programs, options.jobs);
			printTiming("program cases", phaseStarted);
		}

		phaseStarted = Sys.time();
		var wasmOnly = [];
		for (program in TestCatalog.loadWasmOnlyPrograms(options.root))
			if (matches(options, "programs", program.name)) {
				selected++;
				if (options.listOnly)
					Sys.println('programs\t${program.name}');
				else
					wasmOnly.push(program);
			}
		if (!options.listOnly) {
			failures += runner.compileWasmOnlyPrograms(wasmOnly, options.jobs);
			printTiming("Wasm-only program compiles", phaseStarted);
		}

		phaseStarted = Sys.time();
		for (test in TestCatalog.customCases()) {
			if (!matches(options, test.suite, test.name))
				continue;
			selected++;
			if (options.listOnly)
				Sys.println('${test.suite}\t${test.name}');
			else if (!runner.runSourceLocation())
				failures++;
		}
		if (!options.listOnly)
			printTiming("custom cases", phaseStarted);

		if (selected == 0)
			throw new haxe.Exception("No tests matched the requested suite and filter");
		if (options.listOnly)
			return 0;
		Sys.println('Test driver: ${selected - failures} passed, $failures failed, $selected total');
		return failures == 0 ? 0 : 1;
	}

	/** Every driver run owns its scratch directory, including direct Windows invocations. */
	static function createTemporaryDirectory():String {
		var parent = TestPaths.tempRoot();
		if (!FileSystem.exists(parent) || !FileSystem.isDirectory(parent))
			throw new haxe.Exception("No system temporary directory was found");
		for (_ in 0...100) {
			var path = haxe.io.Path.join([parent, 'haxeon-test-${Std.random(1000000000)}-${Std.random(1000000000)}']);
			// mkdir must claim the name atomically; another driver may choose the same name.
			var status = Sys.systemName() == "Windows" ? Sys.command("cmd",
				["/c", "mkdir", path]) : Sys.command("mkdir", [path]);
			if (status == 0)
				return path;
		}
		throw new haxe.Exception("Cannot create a unique test temporary directory");
	}

	static function removeTemporaryDirectory(path:String):Void {
		// Native recursive deletion removes links themselves, never their targets.
		var status = Sys.systemName() == "Windows" ? Sys.command("cmd",
			["/c", "rmdir", "/s", "/q", path]) : Sys.command("rm", [
				"-rf",
				"--",
				path
			]);
		if (status != 0)
			throw new haxe.Exception('Cannot remove test temporary directory "$path"');
	}

	static function printTiming(phase:String, started:Float):Void {
		Sys.println('TIMING: test-driver $phase: ${Std.int((Sys.time() - started) * 1000)}ms');
	}

	static function matches(options:DriverOptions, suite:String, name:String):Bool {
		if (options.suites.indexOf("all") == -1 && options.suites.indexOf(suite) == -1)
			return false;
		return options.filter == null || options.filter.match(name);
	}

	static function parseOptions(args:Array<String>):DriverOptions {
		var root = Sys.getCwd();
		var suites = ["all"];
		var filter:Null<EReg> = null;
		var listOnly = false;
		var checkReuse = false, checkIsolation = false, release = false, freshMains = false;
		var jobs = 1;
		var index = 0;
		while (index < args.length) {
			switch args[index++] {
				case "--root":
					if (index == args.length)
						throw new haxe.Exception("--root requires a path");
					root = args[index++];
				case "--suite":
					if (index == args.length)
						throw new haxe.Exception("--suite requires a name");
					suites = args[index++].split(",");
				case "--test":
					if (index == args.length)
						throw new haxe.Exception("--test requires a regular expression");
					filter = new EReg(args[index++], "i");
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
						throw new haxe.Exception("--jobs requires a positive integer");
					var parsed:Null<Int> = Std.parseInt(args[index++]);
					if (parsed == null || parsed < 1)
						throw new haxe.Exception("--jobs requires a positive integer");
					jobs = parsed;
				case argument:
					throw new haxe.Exception('Unknown test driver argument: $argument');
			}
		}
		return {
			root: FileSystem.fullPath(root),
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

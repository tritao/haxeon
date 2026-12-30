package cli.dev;

import cli.ProfileCapture;
import cli.dev.SuiteManifest.Suite;
import cli.dev.SuiteManifest.SuiteFilter;
import compiler.core.Paths;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import project.Sdk;
import std.bytes.Bytes;
import std.fs.FileHandle;
import std.fs.FileTree;
import std.fs.Files;
import std.io.Stdio;
import std.process.Environment;
import std.process.ShellQuote;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;
import std.time.Clock;
import std.time.DateTime;

typedef SuiteRunOptions = {
	final mode:String;
	final jobs:Int;

	/** Gate mode: refuse a dirty tree (unless GATE_ALLOW_DIRTY=1), write to out/gate/<commit>-<mode>-<time>, log instead of streaming. */
	final gate:Bool;

	/** The suites of the mode to run; all of them when absent. */
	final ?filter:SuiteFilter;
}

private typedef SuiteResult = {
	final suite:Suite;

	/** Null when the suite was skipped. */
	final status:Null<Int>;

	final seconds:Int;
	final skipReason:Null<String>;
	final log:String;
}

/**
 * Runs a mode of tests/suites.txt: one native build and one resolution of the prebuilt tools, then every selected suite in list
 * order, lanes in the background and pools at once (see the manifest's header). A failing suite never stops the run; the exit code is
 * 0 only when every suite that ran passed. Each suite has a log in the run directory, and summary.txt there has one line per suite,
 * in the format gate reports quote.
 */
class SuiteRunner {
	static inline final POOL_LIMIT = 6;
	static inline final KEPT_RUNS = 5;

	final home:String;
	final options:SuiteRunOptions;
	final directory:String;
	final summary:FileHandle;
	final summaryMutex = new Mutex();
	final consoleMutex = new Mutex();
	final launchMutex = new Mutex();
	final started = Clock.unixTime();
	final bash = bashPath();
	var failed = false;
	var haveWasmtime:Null<Bool> = null;

	function new(home:String, options:SuiteRunOptions, directory:String) {
		this.home = home;
		this.options = options;
		this.directory = directory;
		Files.createDirectory(directory).unwrap();
		summary = HostFiles.open(Paths.join([directory, "summary.txt"]), Write);
	}

	public static function run(home:String, options:SuiteRunOptions):Int {
		var suites = selected(home, options.mode, options.filter);
		var stamp = ProfileCapture.timestamp(),
			commit = git(home, ["rev-parse", "--short=8", "HEAD"]),
			state = "clean";
		if (git(home, ["status", "--porcelain", "--untracked-files=no"]).trim() != "") {
			if (options.gate && Environment.variable("GATE_ALLOW_DIRTY") != "1") {
				Console.writeError("gate: the tracked tree has changes; commit them or set GATE_ALLOW_DIRTY=1\n");
				Console.writeError(git(home, ["status", "--short", "--untracked-files=no"]));
				return 2;
			}
			state = "dirty";
		}
		var root = Paths.join([home, "out", options.gate ? "gate" : "test"]),
			directory = Paths.join([root, options.gate ? '$commit-${options.mode}-$stamp' : '$stamp-${options.mode}']);
		if (!options.gate)
			pruneRuns(root);
		return new SuiteRunner(home, options, directory).execute(suites, commit, state);
	}

	static function selected(home:String, mode:String, filter:Null<SuiteFilter>):Array<Suite> {
		var suites = SuiteManifest.select(SuiteManifest.parse(Paths.join([home, "tests", "suites.txt"])), mode);
		return filter == null ? suites : SuiteManifest.filter(suites, mode, filter);
	}

	/** The suites a run of a mode with this filter runs, one per line, with their scheduling. */
	public static function list(home:String, mode:String, ?filter:SuiteFilter):Int {
		for (suite in selected(home, mode, filter)) {
			var placement = suite.lane != null ? ' lane=${suite.lane}' : suite.pool != null
				? ' pool=${suite.pool}' : "";
			var shards = suite.shards.length > 0 ? " shard=" + suite.shards.join(",") : "",
				requires = suite.requires.length > 0 ? " requires=" + suite.requires.join(",") : "";
			println('${suite.name}$placement$shards$requires');
		}
		return 0;
	}

	function execute(suites:Array<Suite>, commit:String, state:String):Int {
		record('commit: $commit ($state) branch: ${git(home, ["branch", "--show-current"])}');
		record('mode: ${options.mode} jobs: ${options.jobs}');
		record('date: ${DateTime.now().toIso()} load at start: ${load()} cores: ${cores()}');
		console('${prefix()}${suites.length} suites; logs in $directory');
		if (!setUp()) {
			record("build: FAILED (see build-*.log)");
			failed = true;
			return finish();
		}
		record("build: ok");

		var lanes:Array<{lock:Semaphore, results:Array<SuiteResult>}> = [],
			startedLanes = new Map<String, Bool>(),
			index = 0;
		while (index < suites.length) {
			var suite = suites[index];
			var lane = suite.lane;
			if (lane != null) {
				if (!startedLanes.exists(lane)) {
					startedLanes.set(lane, true);
					lanes.push(startLane(suites.filter(member -> member.lane == lane)));
				}
				index++;
			} else if (suite.pool != null) {
				var end = index;
				while (end < suites.length && suites[end].pool == suite.pool)
					end++;
				runPool(suites.slice(index, end));
				index = end;
			} else {
				runOne(suite, !options.gate);
				index++;
			}
		}
		for (lane in lanes) {
			lane.lock.acquire();
			for (result in lane.results)
				printLog(result);
		}
		return finish();
	}

	/** The native runtime, then the prebuilt tools, pinned in the environment for every suite. */
	function setUp():Bool {
		var nativeLog = Paths.join([directory, "build-native.log"]);
		console('${prefix()}building the native runtime and the prebuilt tools');
		if (runScript('cd ${ShellQuote.posix(home)} || exit 2\nscripts/build-native.sh', nativeLog, false) != 0) {
			console(HostFiles.readText(nativeLog));
			return false;
		}
		var artifacts = new ToolArtifacts(home),
			pins = [
				{variable: "HAXEON_MAIN_HL", main: "compiler.driver.SimpleMain"},
				{variable: "HAXEON_COMPILER_SERVER_HL", main: "cli.CompilerServer"},
				{variable: "HAXEON_COMPILER_HL", main: "compiler.driver.CompilerMain"},
				{variable: "HAXEON_BUILD_HL", main: "cli.dev.BuildMain"},
				{variable: "HAXEON_TEST_CLI_HL", main: "cli.Cli"}
			],
			resolved = new Map<String, String>(),
			errors = [],
			done = new Semaphore(),
			mutex = new Mutex();
		for (pin in pins) {
			var existing = Environment.variable(pin.variable);
			if (existing != null && existing != "" && HostFiles.exists(existing)) {
				mutex.acquire();
				resolved.set(pin.variable, existing);
				mutex.release();
				done.release();
				continue;
			}
			Thread.spawn("haxeon.suite.resolve", () -> {
				try {
					var path = artifacts.resolve({main: pin.main, classPaths: [], defines: []});
					mutex.acquire();
					resolved.set(pin.variable, path);
					mutex.release();
				} catch (error:Exception) {
					mutex.acquire();
					errors.push('${pin.main}: $error');
					mutex.release();
				}
				done.release();
			});
		}
		for (_ in pins)
			done.acquire();
		if (errors.length > 0) {
			console(errors.join("\n"));
			return false;
		}
		// Set before any suite starts: no thread reads or writes the environment after this.
		for (variable in resolved.keys())
			Environment.setVariable(variable, resolved[variable]);
		Environment.setVariable("HAXEON_SDK", Sdk.ofCheckout(home));
		Environment.setVariable("HAXEON_NATIVE_READY", "1");
		// The suites that require Wasmtime run the one found here, wherever it was found.
		var wasmtime = wasmtimePath();
		haveWasmtime = wasmtime != null;
		if (wasmtime != null)
			Environment.setVariable("WASMTIME", wasmtime);
		return true;
	}

	function startLane(members:Array<Suite>):{lock:Semaphore, results:Array<SuiteResult>} {
		var lane = {lock: new Semaphore(), results: []};
		console('${prefix()}lane ${members[0].lane}, in the background: ${members.map(suite -> suite.name).join(" ")}');
		Thread.spawn("haxeon.suite.lane", () -> {
			try {
				for (suite in members)
					lane.results.push(runOne(suite, false));
			} catch (error:Exception) {
				summaryMutex.acquire();
				failed = true;
				summaryMutex.release();
				console('${prefix()}lane ${members[0].lane} failed: $error');
			}
			lane.lock.release();
		});
		return lane;
	}

	function runPool(members:Array<Suite>):Void {
		var limit = Math.max(1, Math.min(options.jobs, POOL_LIMIT)).toInt(),
			results:Array<Null<SuiteResult>> = [for (_ in members) null],
			next = 0,
			mutex = new Mutex(),
			done = new Semaphore(),
			workers = Math.min(limit, members.length).toInt();
		console('${prefix()}pool ${members[0].pool}, $workers at a time: ${members.map(suite -> suite.name).join(" ")}');
		for (_ in 0...workers)
			Thread.spawn("haxeon.suite.pool", () -> {
				try {
					while (true) {
						mutex.acquire();
						var index = next++;
						mutex.release();
						if (index >= members.length)
							break;
						results[index] = runOne(members[index], false);
					}
				} catch (error:Exception) {
					summaryMutex.acquire();
					failed = true;
					summaryMutex.release();
					console('${prefix()}pool ${members[0].pool} worker failed: $error');
				}
				done.release();
			});
		for (_ in 0...workers)
			done.acquire();
		for (result in results)
			if (result != null)
				printLog(result);
	}

	/** Runs a suite to its end; `stream` copies its output to the console as it comes, else the caller prints the log later. */
	function runOne(suite:Suite, stream:Bool):SuiteResult {
		var log = Paths.join([directory, suite.name + ".log"]),
			skip = skipReason(suite);
		if (skip != null) {
			HostFiles.writeText(log, 'SKIP: ${suite.name}: $skip\n');
			if (stream)
				console('SKIP: ${suite.name}: $skip');
			record('${suite.name}: skipped ($skip)');
			return {
				suite: suite,
				status: null,
				seconds: 0,
				skipReason: skip,
				log: log
			};
		}
		if (options.gate && suite.lane == null && suite.pool == null)
			console('${prefix()}${suite.name}');
		Files.createDirectory(suiteOutput(suite)).unwrap();
		var began = Clock.unixTime(),
			status = runScript(script(suite), log, stream),
			seconds = (Clock.unixTime() - began).toInt(),
			timing = 'TIMING: ${suite.name}: ${seconds}s (exit $status)';
		appendLine(log, timing);
		if (stream)
			console(timing);
		if (status != 0) {
			summaryMutex.acquire();
			failed = true;
			summaryMutex.release();
		}
		var line = '${suite.name}: exit $status, $seconds s',
			driver = lastLine(log, "Test driver: ");
		if (driver != null)
			line += ', $driver';
		record(line);
		if (suite.name.startsWith("driver-"))
			record('${suite.name} coverage: ${coverage(log)}');
		return {
			suite: suite,
			status: status,
			seconds: seconds,
			skipReason: null,
			log: log
		};
	}

	/** A directory of the suite's own, for files no other suite may write: HAXEON_SUITE_OUT. */
	function suiteOutput(suite:Suite):String
		return Paths.join([directory, suite.name + ".out"]);

	/**
	 * The query store the suite's compile servers keep. Left alone they keep the user's (Regex.compile(".haxeon").unwrap()/queries), and a store
	 * several suites had filled at once failed later builds of some of their programs ("Unknown IR call").
	 */
	function buildCache(suite:Suite):String
		return Paths.join([directory, suite.name + ".store"]);

	function script(suite:Suite):String {
		var lines = [
			'cd ${ShellQuote.posix(home)} || exit 2',
			'export HAXEON_SUITE_OUT=${ShellQuote.posix(suiteOutput(suite))}',
			'export HAXEON_BUILD_CACHE=${ShellQuote.posix(buildCache(suite))}'
		];
		if (suite.freshNative)
			lines.push("unset HAXEON_NATIVE_READY");
		lines.push(suite.command.replace("{jobs}", '${options.jobs}'));
		return lines.join("\n");
	}

	/** Runs `command` with bash from the repository root, stdout and stderr together into `log` (and the console when streaming). */
	function runScript(command:String, log:String, stream:Bool):Int {
		var bashExecutable = bash;
		if (bashExecutable == null) {
			HostFiles.writeText(log, "No bash: on Windows the suites need Git Bash's bash.exe on the PATH\n");
			return 127;
		}
		launchMutex.acquire();
		var process = try ProcessStatus.start(bashExecutable, ["-c", 'exec 2>&1\n$command']) catch (error:Exception) {
			launchMutex.release();
			HostFiles.writeText(log, 'Could not start bash: $error\n');
			return 127;
		};
		launchMutex.release();
		var input = process.stdin;
		if (input != null)
			input.close();
		var output:Null<FileHandle> = null, buffer = Bytes.alloc(16384);
		var failure:Null<Exception> = null;
		try {
			output = HostFiles.open(log, Write);
			var reader = ProcessStatus.output(process);
			while (true) {
				var count = switch reader.read(buffer, 0, buffer.length) {
					case Ok(count): count;
					case Err(error): throw Exception(error.describe());
				}
				if (count <= 0)
					break;
				HostFiles.written(output.write(buffer, 0, count));
				if (stream) {
					consoleMutex.acquire();
					try {
						HostFiles.written(Stdio.stdout().write(buffer, 0, count));
						Console.flush();
					} catch (error:Exception) {
						consoleMutex.release();
						throw error;
					}
					consoleMutex.release();
				}
			}
		} catch (error:Exception) {
			failure = error;
		}
		if (output != null)
			HostFiles.written(output.close());
		var status = ProcessStatus.wait(process);
		process.close();
		if (failure != null)
			throw failure;
		return status;
	}

	function skipReason(suite:Suite):Null<String> {
		for (variable in suite.unlessEnv)
			if (Environment.variable(variable) == "1")
				return '$variable=1';
		for (tool in suite.requires)
			if (tool == "wasmtime" && !wasmtimeAvailable())
				return "Wasmtime 47.0.0 is not installed; set WASMTIME to its executable";
		return null;
	}

	function wasmtimeAvailable():Bool {
		if (haveWasmtime == null)
			haveWasmtime = wasmtimePath() != null;
		return haveWasmtime;
	}

	/** Wasmtime: WASMTIME, else the pinned copy under .tools, else the one on PATH; null when there is none. */
	function wasmtimePath():Null<String> {
		var configured = Environment.variable("WASMTIME");
		if (configured != null && configured != "")
			return configured;
		var pinned = Paths.join([home, ".tools", "wasmtime-47.0.0", "wasmtime"]);
		if (HostFiles.exists(pinned))
			return pinned;
		return onPath("wasmtime") ? "wasmtime" : null;
	}

	function printLog(result:SuiteResult):Void {
		if (options.gate)
			return;
		console(HostFiles.readText(result.log).trimEnd());
	}

	function finish():Int {
		record('elapsed: ${(Clock.unixTime() - started).toInt()} s load at end: ${load()}');
		var status = failed ? 1 : 0;
		record('exit: $status');
		HostFiles.written(summary.close());
		var text = HostFiles.readText(Paths.join([directory, "summary.txt"]));
		console(options.gate ? text.trimEnd() : 'summary: ${Paths.join([directory, "summary.txt"])}');
		return status;
	}

	/** Counts the program cases a driver log shows passing, by build kind. */
	static function coverage(log:String):String {
		var live = 0, plain = 0, warm = 0, liveWarm = 0;
		for (line in HostFiles.readText(log).split("\n")) {
			if (!line.startsWith("PASS: ") || !line.contains(" source compiled and executed"))
				continue;
			if (line.contains("(live warm edit rebuilds) source compiled"))
				liveWarm++;
			else if (line.contains("(warm edit rebuilds) source compiled"))
				warm++;
			else if (line.contains("(plain build) source compiled"))
				plain++;
			else
				live++;
		}
		return 'programs: $live live, $plain plain, warm-edit: ${warm > 0 ? 'yes ($warm)' : "no"}, '
			+ 'live warm-edit: ${liveWarm > 0 ? 'yes ($liveWarm)' : "no"}';
	}

	function record(line:String):Void {
		summaryMutex.acquire();
		HostFiles.written(summary.writeText(line + "\n"));
		HostFiles.written(summary.flush());
		summaryMutex.release();
	}

	function console(text:String):Void {
		consoleMutex.acquire();
		println(text);
		consoleMutex.release();
	}

	function prefix():String
		return options.gate ? "gate: " : "test: ";

	static function lastLine(path:String, start:String):Null<String> {
		var found:Null<String> = null;
		for (line in HostFiles.readText(path).split("\n"))
			if (line.startsWith(start))
				found = line.trim();
		return found;
	}

	static function appendLine(path:String, line:String):Void {
		var output = HostFiles.open(path, Append);
		HostFiles.written(output.writeText(line + "\n"));
		HostFiles.written(output.close());
	}

	/** The 1-minute load average. /proc files report size 0, so they are read as a stream, not with HostFiles.readText. */
	static function load():String {
		if (!HostFiles.exists("/proc/loadavg"))
			return "n/a";
		var input = HostFiles.open("/proc/loadavg", Read);
		var text = switch input.readText() {
			case Ok(text): text;
			case Err(_): "";
		}
		HostFiles.written(input.close());
		var value = text.split(" ")[0];
		return value == "" ? "n/a" : value;
	}

	static function cores():String
		return try capture("getconf", ["_NPROCESSORS_ONLN"]).trim() catch (_:Exception) "n/a";

	static function git(home:String, arguments:Array<String>):String
		return try capture("git", ["-C", home].concat(arguments)).trimEnd() catch (_:Exception) "";

	static function capture(command:String, arguments:Array<String>):String {
		var process = ProcessStatus.start(command, arguments);
		var text = ProcessStatus.readAll(ProcessStatus.output(process)).toString();
		ProcessStatus.wait(process);
		process.close();
		return text;
	}

	static function onPath(name:String):Bool {
		for (entry in pathEntries())
			if (HostFiles.exists(Paths.join([entry, name])))
				return true;
		return false;
	}

	static function pathEntries():Array<String> {
		var path = Environment.variable("PATH");
		return path == null ? [] : path.split(HostSystem.isWindows() ? ";" : ":").filter(entry -> entry != "");
	}

	/**
	 * The bash the suites run on. On Windows the PATH may list System32 or Microsoft\WindowsApps before Git Bash (a
	 * PowerShell session's does), and their bash.exe is WSL's launcher, so the first bash.exe on the PATH is taken
	 * passing over WSL's launchers; null when only those are there.
	 */
	static function bashPath():Null<String> {
		if (!HostSystem.isWindows())
			return "bash";
		var comparable = (directory:String) -> Paths.addTrailingSlash(Paths.normalize(directory)).toLowerCase(),
			systemRoot = Environment.variable("SystemRoot"),
			windows = systemRoot == null || systemRoot == "" ? null : comparable(systemRoot);
		for (entry in pathEntries()) {
			var directory = comparable(entry);
			if (directory.endsWith("/microsoft/windowsapps/"))
				continue;
			if (windows != null && directory.startsWith(windows))
				continue;
			var candidate = Paths.addTrailingSlash(entry) + "bash.exe";
			if (HostFiles.exists(candidate))
				return candidate;
		}
		return null;
	}

	/** Keeps the newest runs of `dev test` (gate runs are reports and are kept). */
	static function pruneRuns(root:String):Void {
		if (!HostFiles.exists(root))
			return;
		var runs = HostFiles.readDirectory(root).filter(entry -> HostFiles.isDirectory(Paths.join([root, entry])));
		runs.sort((a, b) -> a < b ? 1 : a > b ? -1 : 0);
		for (index in KEPT_RUNS - 1...runs.length)
			FileTree.removeAll(Paths.join([root, runs[index]])).unwrap();
	}
}

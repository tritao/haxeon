package driver;

import std.Exception;
import driver.CompileWorkers.CompileOutcome;
import driver.CompileWorkers.CompileWorker;
import driver.TestCatalog;
import driver.TestCatalog.CompileStep;
import driver.TestCatalog.ExecutableCase;
import driver.TestCatalog.NamedCase;
import driver.TestCatalog.ProgramCase;
import driver.TestCatalog.WasmOnlyProgram;
import compiler.core.Paths;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.process.ChildOutput;
import std.process.Environment;
import std.thread.AtomicBool;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;
import std.time.Clock;
import std.process.Child;

private typedef CommandResult = {
	var status:Int;
	var output:String;
}

private typedef ProgramResult = {
	var index:Int;
	var passed:Bool;
	var output:String;
}

/** A program case built and run once as a live build (a `Compiler`'s default) and once as a plain build, which prunes what nothing reaches. */
private typedef ProgramRun = {
	var test:ProgramCase;
	var plain:Bool;

	/** Built, edited three times and rebuilt in one compile server session, each rebuild compared with a fresh build (`warmEdit`). */
	var warm:Bool;
}

private typedef ActiveProgram = {
	var index:Int;
	var run:ProgramRun;
	var command:RunningCommand;
}

/** A command in flight, its output drained as it runs: `finish` waits for it and returns its status and output. */
private typedef RunningCommand = {
	var finish:Void->CommandResult;
}

private typedef ActiveCompile = {
	var index:Int;
	var run:ProgramRun;
	var compile:RunningCommand;
}

/** One step of a test pipeline; `failure` returns a message when the exit status fails the test. */
private typedef PipelineStep = {
	var run:Void->CommandResult;
	var failure:Int->Null<String>;
}

/** Steps that run in order until one fails; `success` is printed when all of them pass. */
private typedef Pipeline = {
	var name:String;
	var steps:Array<PipelineStep>;
	var success:String;
}

class TestRunner {
	final root:String;
	final hl:String;

	/** `--check-reuse`: programs are also rebuilt warm, and every compile checks what it reuses (`CompileOptions.checkReuse`). */
	public var checkReuse = false;

	/**
	 * `--check-isolation`: each program is also compiled in a compile server started for it alone, and must come out byte for byte as
	 * it does in the shared server, after whatever that server compiled before. A difference is state one compile left in the process
	 * for the next (see CompilerStaticsMain).
	 */
	public var checkIsolation = false;

	/** `--release`: only plain builds, as release builds (`--build-mode=release`), whose code generation differs from development's. */
	public var release = false;

	/** `--fresh-mains`: every test main runs in a process of its own, never in a worker that ran others (`MainWorkers`). */
	public var freshMains = false;

	/**
	 * The command that starts a compile server (the rendezvous path is appended): the server prebuilt to HashLink bytecode
	 * (`HAXEON_COMPILER_SERVER_HL`, which `haxeon dev test-driver` provides).
	 */
	final serverCommand:Array<String>;

	public function new(root:String) {
		this.root = root;
		var suffix = HostSystem.systemName() == "Windows" ? ".exe" : "";
		var sdk = Environment.variable("HAXEON_SDK");
		if (sdk == null || sdk == "")
			throw new Exception("HAXEON_SDK is not set");
		hl = Paths.join([sdk, "bin", "hl" + suffix]);
		var server = Environment.variable("HAXEON_COMPILER_SERVER_HL");
		if (server == null || !HostFiles.exists(server))
			throw new Exception('HAXEON_COMPILER_SERVER_HL names no compile server build ($server); run the driver through `haxeon dev test-driver`');
		serverCommand = [hl, "--gc-full-only", server];
		configureRuntimeLibraryPath();
	}

	/** The compile servers the programs compile in, while `runPrograms` runs. */
	var workers:Null<CompileWorkers> = null;

	function compileWorkers():CompileWorkers {
		var current = workers;
		if (current == null) {
			current = new CompileWorkers(serverCommand, Paths.join([
				TestPaths.tempRoot(),
				'haxeon-compile-workers-${SystemRandom.next(0x3fffffff)}'
			]));
			workers = current;
		}
		return current;
	}

	function closeCompileWorkers():Void {
		var current = workers;
		if (current != null)
			current.close();
		workers = null;
	}

	/** The compile request for `source`, built into `output`: a live build unless `plain`, with the run's options. */
	function programRequest(source:String, output:String, run:ProgramRun, roots:Array<String>):Array<String> {
		var arguments = [
			"--target=hl",
			"--entry=" + Paths.withoutExtension(Paths.withoutDirectory(source)),
			"--output=" + output
		];
		for (root in roots)
			arguments.push("--root=" + root);
		if (!run.plain)
			arguments.push("--live");
		else {
			if (release) {
				arguments.push("--build-mode=release");
				arguments.push("--verify-ir");
			}
		}
		if (checkReuse)
			arguments.push("--check-reuse");
		arguments.push(source);
		return arguments;
	}

	/**
	 * Compiles a program to HashLink in a compile server, in a fresh session; a warm run builds and rebuilds it in one, on a thread
	 * of its own from now, so warm runs overlap each other and the other compiles as single requests do.
	 */
	function compileProgram(source:String, output:String, run:ProgramRun):RunningCommand {
		if (run.warm) {
			compileWorkers();
			var result:Null<CommandResult> = null, done = new Semaphore();
			Thread.spawn("test", () -> {
				result = try warmEdit(source, output, run) catch (error:Exception) {
					status: 1, output: 'the warm edit rebuilds of $source failed: $error\n'
				};
				done.release();
			});
			return {finish: () -> {
				done.acquire();
				return result ?? throw new Exception('the warm edit rebuilds of $source gave no result');
			}
			};
		}
		var roots = programRoots(run.test, [Paths.directory(source)]),
			pending = compileWorkers().start(programRequest(source, output, run, roots).concat(["--session=fresh"]));
		// One build per program is checked, the live one, which keeps the most of a compile's state.
		if (!checkIsolation || run.plain)
			return {finish: () -> pending.finish()};
		var alone = output + ".isolated",
			isolated = compileWorkers().isolated(programRequest(source, alone, run, roots).concat(["--session=fresh"]));
		return {finish: () -> {
			var shared = pending.finish(), own = isolated.finish();
			var result = shared;
			if (shared.status == 0 && own.status != 0)
				result = {
					status: 1,
					output: shared.output + own.output
						+ '$source compiled in the shared compile server but not in one of its own\n'
				};
			else if (shared.status == 0
				&& (!HostFiles.exists(alone) || HostFiles.readBytes(output).compare(HostFiles.readBytes(alone)) != 0))
				result = {
					status: 1,
					output: shared.output
						+ '$source compiles differently in a compile server that compiled other programs before it than in one of its own: '
						+ 'an earlier compile left state in the process\n'
				};
			for (name in HostFiles.readDirectory(Paths.directory(alone)))
				if (name.startsWith(Paths.withoutDirectory(alone)))
					HostFiles.deleteFile(Paths.join([Paths.directory(alone), name]));
			return result;
		}
		};
	}

	/** `directories`, then the source roots the program's manifest row names. */
	function programRoots(test:ProgramCase, directories:Array<String>):Array<String>
		return directories.concat([for (extra in test.roots) Paths.join([root, extra])]);

	/**
	 * Warm-rebuild coverage for a program: build it, add a function nothing reaches and rebuild in the same session, add a kept function
	 * (so the module changes) and rebuild, then put both inside the file and rebuild again. Each rebuild must be the bytes of a fresh
	 * session's build of the same text; with `--check-reuse` the compiler also compares what it reused with what it would have built.
	 * Last, the original is built with its bodies typed in reverse order (`--reverse-typing-order`), which must not change a byte.
	 * The edits are made to a copy of the program, so the other builds of it never see them; the program's own directory stays a root.
	 */
	function warmEdit(source:String, output:String, run:ProgramRun):CommandResult {
		var original = HostFiles.readText(source),
			name = Paths.withoutDirectory(source),
			temp = Environment.variable("TMPDIR");
		if (temp == null || temp == "")
			temp = HostSystem.systemName() == "Windows" ? Environment.variable("TEMP") : "/tmp";
		if (temp == null || temp == "")
			temp = "/tmp";
		var directory = Paths.join([
			temp,
			'haxeon-warm-edit-${run.test.name}${run.plain ? "" : "-live"}-${SystemRandom.next(0x3fffffff)}'
		]);
		HostFiles.createDirectory(directory);
		var copy = Paths.join([directory, name]),
			roots = programRoots(run.test, [directory, Paths.directory(source)]);
		var unused = "\nfunction __warmEditUnused():Int return 1;\n";
		// The third edit lands inside the file, after the last top-level closing brace before the middle of the file, so the declarations
		// before it keep their ranges and the ones after it move: both kinds of function must come out as a fresh build has them.
		var kept = "@:keep function __warmEditKept():Int return 424242;\n";
		var half = original.byteLength() >> 1,
			cut:Null<std.text.TextIndex> = null,
			brace = original.find("\n}\n");
		while (brace != null && original.slice(original.startIndex(), brace).byteLength() <= half) {
			cut = brace;
			brace = original.find("\n}\n", original.indexAfter(brace));
		}
		var inside = original + unused + kept;
		if (cut != null) {
			var after = original.indexAfter(original.indexAfter(original.indexAfter(cut)));
			inside = original.slice(original.startIndex(), after) + unused + kept + original.slice(after);
		}
		var edits = [original + unused, original + unused + kept, inside],
			labels = ["a function nothing reaches, appended", "a kept function, appended", "functions inside the file"];
		function build(worker:CompileWorker, text:String, into:String, session:String,
				?flags:Array<String>):CommandResult {
			HostFiles.writeText(copy, text);
			return worker.compile(programRequest(copy, into, run, roots).concat(["--session=" + session])
				.concat(flags == null ? [] : flags));
		}
		var log = new std.text.StringBuilder();
		var result = compileWorkers().with(worker -> {
			var first = build(worker, original, Paths.join([directory, "warm-0.hl"]), "fresh");
			log.append(first.output);
			if (first.status != 0)
				return first;
			for (index in 0...edits.length) {
				var warm = build(worker, edits[index], Paths.join([directory, 'warm-${index + 1}.hl']), "reuse");
				log.append(warm.output);
				if (warm.status != 0)
					return warm;
			}
			// A live session's builds patch one module, whose layout keeps what earlier builds published, so its bytes are not a
			// fresh build's: its reuse checks compare each warm program with a fresh one (`--check-reuse`), and its last module runs.
			if (!run.plain) {
				var last = Paths.join([directory, 'warm-${edits.length}.hl']);
				if (!worker.awaitLiveModule(last))
					return {
						status: 1,
						output: 'the compile server answered the live rebuild of $source but never wrote its whole module (no $last.live.full)\n'
					};
				HostFiles.writeBytes(output, HostFiles.readBytes(last));
				return {status: 0, output: 'compiled $source (live warm edit rebuilds) -> $output\n'};
			}
			// The fresh builds come last: each starts the session over.
			for (index in 0...edits.length) {
				var fresh = build(worker, edits[index], Paths.join([directory, 'fresh-${index + 1}.hl']), "fresh");
				log.append(fresh.output);
				if (fresh.status != 0)
					return fresh;
				var warmBytes = HostFiles.readBytes(Paths.join([directory, 'warm-${index + 1}.hl'])),
					freshBytes = HostFiles.readBytes(Paths.join([directory, 'fresh-${index + 1}.hl']));
				if (warmBytes.compare(freshBytes) != 0)
					return {
						status: 1,
						output: 'a warm rebuild of $source differs from a fresh build of the same text (edit ${index + 1}: ${labels[index]})\n'
					};
			}
			// Typing a body depends only on the program and the body: typing them in reverse order must give the same bytes.
			var reversed = build(worker, original, Paths.join([directory, "reversed-0.hl"]), "fresh",
				["--reverse-typing-order"]);
			log.append(reversed.output);
			if (reversed.status != 0)
				return reversed;
			if (HostFiles.readBytes(Paths.join([directory, "warm-0.hl"]))
				.compare(HostFiles.readBytes(Paths.join([directory, "reversed-0.hl"]))) != 0)
				return {
					status: 1,
					output: 'a build of $source that types its bodies in reverse order (--reverse-typing-order) differs from one in declaration order\n'
				};
			HostFiles.writeBytes(output, HostFiles.readBytes(Paths.join([directory, 'warm-${edits.length}.hl'])));
			return {status: 0, output: 'compiled $source (warm edit rebuilds) -> $output\n'};
		});
		removeDirectory(directory);
		return {status: result.status, output: log.toString() + result.output};
	}

	static function removeDirectory(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		for (entry in HostFiles.readDirectory(path)) {
			var child = Paths.join([path, entry]);
			if (HostFiles.isDirectory(child))
				removeDirectory(child);
			else
				HostFiles.deleteFile(child);
		}
		HostFiles.deleteDirectory(path);
	}

	/**
	 * Programs whose warm edit rebuild is known to differ from a fresh build, by name, with the design item that fixes each. A name here
	 * is an expected failure: the case passes while the rebuild still differs in that way, and FAILS once it stops differing, so the
	 * marker cannot outlive its cause. Nothing else is allowed to fail; do not add a name without a note that explains it.
	 */
	static final warmEditKnownFailures:Map<String, String> = [];

	/** The result for a warm edit build of a program that is marked as a known failure, or null when `run` is not such a build. */
	static function knownWarmFailure(run:ProgramRun, compilation:CommandResult):Null<{passed:Bool, output:String}> {
		var note = run.warm ? warmEditKnownFailures.get(run.test.name) : null;
		if (note == null)
			return null;
		if (compilation.status == 0)
			return {
				passed: false,
				output: compilation.output
					+ 'FAIL: ${runName(run)} is marked as a known failure ($note) but its warm rebuild now equals a fresh build: remove the marker\n'
			};
		if (!compilation.output.contains("differs from a fresh build"))
			return {
				passed: false,
				output: compilation.output
					+ 'FAIL: ${runName(run)} is marked as a known failure ($note) but failed in another way\n'
			};
		return {passed: true, output: 'PASS: ${runName(run)} is a known failure, as marked ($note)\n'};
	}

	/** Starts a program in a directory of its own (`RunDirectory`). */
	function startProgram(compiled:String, ?arguments:Array<String>):Child
		return RunDirectory.run(root, [hl, compiled].concat(arguments == null ? [] : arguments));

	/** Programs must not name the shared tree: relative paths resolve in the run's own directory, absolute ones would escape it. */
	function sharedTreeReference(source:String):Bool
		return HostFiles.readText(source).contains(root);

	static function runName(run:ProgramRun):String
		return run.test.name
			+ (run.warm ? (run.plain ? " (warm edit rebuilds)" : " (live warm edit rebuilds)") : run.plain
			? " (plain build)" : "");

	static function runOutput(root:String, run:ProgramRun):String
		return Paths.join([
			root,
			"out",
			run.test.name + (run.warm ? (run.plain ? ".warm" : ".live.warm") : run.plain ? ".plain" : "") + ".hl"
		]);

	/** The test mains' program, once `buildMains` built it: its path, or null when it did not compile. */
	var mainsProgram:Null<String> = null;

	/** The processes that run the mains of `mainsProgram`, from the first that needs one until `closeMainWorkers`. */
	var mainWorkers:Null<MainWorkers> = null;

	final mainWorkersLock = new Mutex();

	/** The TestCatalog.ownProgramMains `buildMains` built, each alone: their paths. One that did not compile is absent. */
	final ownPrograms:Map<String, String> = [];

	/**
	 * Builds the test mains a run needs with Haxeon: one program for all of them, which runs the mains it is
	 * told to (`NamedMains`), so the compiler's sources are typed once, not once per main; and each of TestCatalog.ownProgramMains alone, for they
	 * measure their own allocation. `jobs` builds run at a time: each holds the whole compiler's sources, so more of them than
	 * that exhaust a small machine's memory. The servers stop here for the same reason, not once the mains have run. A main that
	 * does not compile says why, and fails.
	 */
	public function buildMains(mains:Array<String>, jobs:Int):Void {
		var shared:Array<String> = [], own:Array<String> = [];
		for (main in mains)
			if (!shared.contains(main) && !own.contains(main))
				(TestCatalog.ownProgramMains.contains(main) ? own : shared).push(main);
		var running:Array<Void->Void> = [];
		function start(directory:String, name:String, mains:Array<String>, @:escaping built:String->Void):Void {
			if (running.length >= jobs)
				finishOldest(running);
			var build = startMainsBuild(directory, name, mains);
			running.push(() -> {
				var output = build.finish();
				if (output != null)
					built(output);
			});
		}
		for (main in own)
			start(Paths.join(["own", main]), main + "Program", [main], output -> ownPrograms.set(main, output));
		if (shared.length > 0)
			start("shared", SHARED_MAINS, shared, output -> mainsProgram = output);
		while (running.length > 0)
			finishOldest(running);
		closeCompileWorkers();
	}

	static function finishOldest(running:Array<Void->Void>):Void {
		var finish = running.shift();
		if (finish != null)
			finish();
	}

	/** The program that holds every test main but TestCatalog.ownProgramMains. */
	static inline final SHARED_MAINS = "TestMains";

	/** A program `name` that runs `mains`: the one main of a program of its own, or those `NamedMains` is told to. */
	static function mainsSource(name:String, mains:Array<String>):String {
		var source = new std.text.StringBuilder();
		source.append('// Generated by tests/driver/TestRunner.hx.\nclass $name {\n\tstatic function main():Void {\n');
		if (name != SHARED_MAINS)
			source.append('\t\t@:privateAccess ${mains[0]}.main();\n');
		else {
			source.append("\t\tdriver.NamedMains.run(name -> switch name {\n");
			for (main in mains)
				source.append('\t\t\tcase "$main": @:privateAccess $main.main();\n');
			source.append("\t\t\tcase _: throw new Exception('no named main ' + name);\n\t\t});\n");
		}
		source.append("\t}\n}\n");
		return source.toString();
	}

	/**
	 * Starts building `mains` with Haxeon as the program `name`, in out/test-mains/`directory`. Its `finish` gives the program's
	 * path, or null, after saying why, when it does not compile.
	 */
	function startMainsBuild(directory:String, name:String, mains:Array<String>):{finish:Void->Null<String>} {
		var directory = Paths.join([root, "out", "test-mains", directory]),
			source = Paths.join([directory, name + ".hx"]),
			output = Paths.join([directory, name + ".hl"]);
		HostFiles.createDirectory(directory);
		HostFiles.writeText(source, mainsSource(name, mains));
		var arguments = [
			"--target=hl",
			"--entry=" + name,
			"--output=" + output,
			"--root=" + directory
		];
		for (path in [
			"src",
			"tests",
			"tests/compiler",
			"tests/runtime",
			"tests/tooling",
			"tests/profiler"
		])
			arguments.push("--root=" + Paths.join([root, path]));
		arguments = arguments.concat(build.CompilerSources.packageArguments(root));
		var pending = compileWorkers().start(arguments.concat([source, "--session=fresh"]));
		return {finish: () -> {
			var compiled = pending.finish();
			if (compiled.status != 0)
				println(compiled.output + 'FAIL: $name does not compile');
			compiled.status == 0 ? output : null;
		}
		};
	}

	/**
	 * Runs the test main `main`, built by `buildMains`, or fails at once when its program did not compile. It runs in a worker that
	 * may have run others (`MainWorkers`), unless it has arguments, which a process gets when it starts, or needs a process of
	 * its own (TestCatalog.freshProcessMains).
	 */
	function runMain(main:String, ?arguments:Array<String>):CommandResult {
		var own = TestCatalog.ownProgramMains.contains(main), program = own ? ownPrograms.get(main) : mainsProgram;
		if (program == null)
			return {status: 1, output: ""};
		if (!own && !freshMains && (arguments == null || arguments.length == 0)
			&& !TestCatalog.freshProcessMains.contains(main))
			return workersOf(program).run(main, DEFAULT_PROCESS_TIMEOUT_SECONDS);
		return finishCommand(NamedMains.start(main, () -> startProgram(program, arguments)));
	}

	function workersOf(program:String):MainWorkers {
		mainWorkersLock.acquire();
		var workers = mainWorkers ?? new MainWorkers(root, hl, program);
		mainWorkers = workers;
		mainWorkersLock.release();
		return workers;
	}

	/** Ends the processes the test mains ran in; called once the last main has run. */
	public function closeMainWorkers():Void {
		mainWorkers?.close();
		mainWorkers = null;
	}

	public function runNamedMains(tests:Array<NamedCase>, jobs:Int):Int
		return runPipelines([for (test in tests) {
			var name = test.name;
			{
				name: name,
				steps: [{
					run: () -> runMain(name),
					failure: status -> status == 0 ? null : 'FAIL: $name exited with $status'
				}],
				success: ""
			};
		}], jobs);

	public function runExecutables(tests:Array<ExecutableCase>, jobs:Int):Int
		return runPipelines([for (test in tests) executablePipeline(test)], jobs);

	function executablePipeline(test:ExecutableCase):Pipeline {
		var output = Paths.join([root, "out", test.output]),
			setupFailure = (status:Int) -> status == 0 ? null : 'FAIL: ${test.name} setup failed',
			steps:Array<PipelineStep> = switch test.compile {
				case Generator(main, arguments):
					[{run: () -> runMain(main, resolveArguments(output, arguments)), failure: setupFailure}];
				case Program(_): [];
			},
				expected = test.expectedExit,
				exitDescription = (status:Int) -> expected == null ? 'non-zero exit $status' : 'exit $expected';
		steps.push({run: () -> switch test.compile {
			case Program(main): runMain(main, resolveArguments(output, test.runtimeArguments));
			case _: finishCommand(startProgram(output, resolveArguments(output, test.runtimeArguments)));
		},
			failure: status -> (expected == null ? status != 0 : status == expected)
			? null : 'FAIL: ${test.name} expected ${exitDescription(status)}, got $status'});
		return {
			name: test.name,
			steps: steps,
			success: 'PASS: ${test.message} (${expected == null ? "non-zero exit" : 'exit $expected'})'
		};
	}

	/** Runs pipelines on `jobs` threads, each taking the next that waits, and reports each test's output in catalog order. */
	function runPipelines(pipelines:Array<Pipeline>, jobs:Int):Int {
		var results:Array<Null<ProgramResult>> = [],
			next = 0,
			lock = new Mutex(),
			ended = new Semaphore(),
			took:Array<{name:String, seconds:Float}> = [];
		results.resize(pipelines.length);
		function runNext():Bool {
			lock.acquire();
			var index = next++;
			lock.release();
			if (index >= pipelines.length)
				return false;
			var started = Clock.unixTime(),
				pipeline = pipelines[index],
				result = try runPipeline(pipeline, index) catch (error:Exception) {
					index: index, passed: false, output: 'FAIL: ${pipeline.name} did not run: $error\n'
				};
			lock.acquire();
			results[index] = result;
			took.push({name: pipeline.name, seconds: Clock.unixTime() - started});
			lock.release();
			return true;
		}
		var threads = Math.trunc(Math.min(jobs, pipelines.length));
		for (_ in 0...threads)
			Thread.spawn("test", () -> {
				while (runNext()) {}
				ended.release();
			});
		for (_ in 0...threads)
			ended.acquire();
		var failures = reportResults(finished(results));
		took.sort((a, b) -> a.seconds < b.seconds ? 1 : a.seconds > b.seconds ? -1 : 0);
		if (took.length > 1)
			println('TIMING: test-driver slowest cases: ' + [
				for (entry in took.slice(0, SLOWEST_SHOWN)) '${entry.name} ${Math.round(entry.seconds * 1000)}ms'
			].join(", "));
		return failures;
	}

	/** How many of a run's slowest cases it names. */
	static inline final SLOWEST_SHOWN = 8;

	static function runPipeline(pipeline:Pipeline, index:Int):ProgramResult {
		var output = new std.text.StringBuilder();
		for (step in pipeline.steps) {
			var command = step.run(), failure = step.failure(command.status);
			output.append(command.output);
			if (failure != null)
				return {index: index, passed: false, output: output.toString() + failure + "\n"};
		}
		if (pipeline.success != "")
			output.append(pipeline.success + "\n");
		return {index: index, passed: true, output: output.toString()};
	}

	/** `results` once every job wrote its own, by the index of the job: jobs finish in any order. */
	static function finished(results:Array<Null<ProgramResult>>):Array<ProgramResult>
		return [for (result in results) result ?? throw new Exception("a job wrote no result")];

	public function runProgram(test:ProgramCase):Bool {
		var failed = false;
		for (run in runsOf(test)) {
			var result = runProgramCaptured(run, 0);
			Console.write(result.output);
			failed = failed || !result.passed;
		}
		closeCompileWorkers();
		return !failed;
	}

	/**
	 * The builds of one program: live and plain, and, when the driver checks reuse (`--check-reuse`), builds of each that are edited and
	 * rebuilt warm. A cold compile in a fresh process reuses nothing, so only those exercise the checks on a program.
	 * `--release` changes only the plain builds, and `--check-isolation` checks only the live ones: such a run leaves out the
	 * builds that would repeat the default run's.
	 */
	function runsOf(test:ProgramCase):Array<ProgramRun> {
		var kinds:Array<Bool> = [];
		if (!release || checkIsolation)
			kinds.push(false);
		if (!checkIsolation || release)
			kinds.push(true);
		var runs:Array<ProgramRun> = [], warmths = checkReuse ? [false, true] : [false];
		for (warm in warmths)
			for (plain in kinds)
				runs.push({test: test, plain: plain, warm: warm});
		return runs;
	}

	/** Every program is built and run live and plain (`runsOf`), so a difference between the modes fails a case. */
	public function runPrograms(tests:Array<ProgramCase>, jobs:Int):Int {
		if (tests.length == 0)
			return 0;
		var named = [
			for (test in tests)
				if (sharedTreeReference(Paths.join([root, "tests", "programs", test.name + ".hx"]))) test.name
		];
		if (named.length > 0) {
			Console.write([
				for (name in named)
					'FAIL: $name names the shared tree ($root); a program reaches files by relative path, which resolves in its own directory\n'
			].join(""));
			return named.length;
		}
		var runs:Array<ProgramRun> = [for (test in tests) for (run in runsOf(test)) run];
		compileWorkers().prestart(Math.trunc(Math.max(1, Math.min(jobs, runs.length))));
		var failures = 0;
		if (jobs == 1) {
			for (run in runs) {
				var result = runProgramCaptured(run, 0);
				Console.write(result.output);
				if (!result.passed)
					failures++;
			}
		} else
			failures = reportResults(runProgramsParallel(runs, Math.trunc(Math.min(jobs, runs.length))));
		closeCompileWorkers();
		return failures;
	}

	/**
		Compiles each program only the Wasm suites run for wasm32 and Wasm GC, `jobs` at a time, and runs none: a language rule
		that rejects one fails here, not first in those suites.
	 **/
	public function compileWasmOnlyPrograms(programs:Array<WasmOnlyProgram>, jobs:Int):Int {
		var builds = [for (program in programs) for (target in ["wasm32", "wasm-gc"]) {program: program,
			target: target}];
		if (builds.length == 0)
			return 0;
		var directory = Paths.join([root, "out", "test-wasm-only"]);
		HostFiles.createDirectory(directory);
		var running:Array<{name:String, pending:{finish:Void->CompileOutcome}}> = [], failures = 0;
		function finishOldest():Void {
			var oldest = running.shift();
			if (oldest == null)
				return;
			var outcome = oldest.pending.finish();
			if (outcome.status == 0)
				println('PASS: ${oldest.name} compiles');
			else {
				Console.write(outcome.output);
				println('FAIL: ${oldest.name} does not compile');
				failures++;
			}
		}
		for (build in builds) {
			if (running.length >= jobs)
				finishOldest();
			var name = build.program.name, source = Paths.join([root, "tests", "programs", name + ".hx"]);
			var arguments = [
				"--target=" + build.target,
				"--entry=" + name,
				"--output=" + Paths.join([directory, '$name-${build.target}.wasm']),
				"--root=" + Paths.join([root, "tests", "programs"])
			];
			for (extra in build.program.roots)
				arguments.push("--root=" + Paths.join([root, extra]));
			running.push({
				name: '$name (${build.target})',
				pending: compileWorkers().start(arguments.concat([source, "--session=fresh"]))
			});
		}
		while (running.length > 0)
			finishOldest();
		closeCompileWorkers();
		return failures;
	}

	function reportResults(results:Array<ProgramResult>):Int {
		var failures = 0;
		for (result in results) {
			Console.write(result.output);
			if (!result.passed)
				failures++;
		}
		return failures;
	}

	function runProgramsParallel(runs:Array<ProgramRun>, jobs:Int):Array<ProgramResult> {
		var results:Array<Null<ProgramResult>> = [];
		var compileOutput:Array<Null<String>> = [];
		results.resize(runs.length);
		compileOutput.resize(runs.length);
		var compiled:Array<Int> = [];
		var next = 0;
		var compiling:Array<ActiveCompile> = [];
		var compileStarted = Clock.unixTime();
		var progressLock = new Mutex();
		var waitingOn = "starting program compiles";
		var stopWatch = new Semaphore();
		function setWaiting(label:String):Void {
			progressLock.acquire();
			waitingOn = label;
			progressLock.release();
		}
		Thread.spawn("test", () -> {
			while (!stopWatch.tryAcquire(60)) {
				progressLock.acquire();
				var label = waitingOn;
				progressLock.release();
				println('PROGRESS: test-driver programs waiting on: $label');
				Console.flush();
			}
		});
		try {
			while (next < runs.length || compiling.length > 0) {
				while (next < runs.length && compiling.length < jobs) {
					var run = runs[next];
					var source = Paths.join([root, "tests", "programs", run.test.name + ".hx"]);
					compiling.push({
						index: next,
						run: run,
						compile: compileProgram(source, runOutput(root, run), run)
					});
					next++;
				}
				var job = compiling.shift() ?? throw new Exception("no program is compiling");
				setWaiting('compile ${runName(job.run)} (${job.index + 1}/${runs.length})');
				var compilation = job.compile.finish();
				compileOutput[job.index] = compilation.output;
				var known = knownWarmFailure(job.run, compilation);
				if (known != null)
					results[job.index] = {index: job.index, passed: known.passed, output: known.output};
				else if (compilation.status == 0)
					compiled.push(job.index);
				else
					results[job.index] = {
						index: job.index,
						passed: false,
						output: compilation.output + 'FAIL: ${runName(job.run)} failed to compile\n'
					};
			}
			println('TIMING: test-driver program compiles: ${Math.round((Clock.unixTime() - compileStarted) * 1000)}ms (${compiled.length}/${runs.length})');
			Console.flush();

			// A program's builds run one at a time: a program writes the files it names (out/<name>...), and on Windows its runs
			// share one directory, where they would race on them; other programs run alongside.
			var pending = compiled.copy(), active:Array<ActiveProgram> = [];
			var executed = 0;
			while (pending.length > 0 || active.length > 0) {
				while (active.length < jobs) {
					var position = -1;
					for (candidate in 0...pending.length) {
						var name = runs[pending[candidate]].test.name;
						if (!active.exists(running -> running.run.test.name == name)) {
							position = candidate;
							break;
						}
					}
					if (position < 0)
						break;
					var index = pending[position], run = runs[index];
					pending.splice(position, 1);
					active.push({
						index: index,
						run: run,
						command: drain(startProgram(runOutput(root, run)), PROGRAM_TIMEOUT_SECONDS)
					});
				}
				var job = active.shift() ?? throw new Exception("no program is running");
				setWaiting('run ${runName(job.run)} (${executed + 1}/${compiled.length})');
				var execution = job.command.finish();
				executed++;
				var expected = job.run.test.expectedExit;
				var passed = execution.status == expected;
				var message = passed ? 'PASS: ${runName(job.run)} source compiled and executed (exit $expected)\n'
					: 'FAIL: ${runName(job.run)} expected exit $expected, got ${execution.status}\n';
				results[job.index] = {
					index: job.index,
					passed: passed,
					output: (compileOutput[job.index] ?? throw new Exception("a program ran before it compiled"))
						+ execution.output + message
				};
			}
		} catch (error:Exception) {
			stopWatch.release();
			throw error;
		}
		stopWatch.release();
		return finished(results);
	}

	function runProgramCaptured(run:ProgramRun, index:Int):ProgramResult {
		var source = Paths.join([root, "tests", "programs", run.test.name + ".hx"]);
		var output = runOutput(root, run), test = run.test;
		var compilation = compileProgram(source, output, run).finish();
		var known = knownWarmFailure(run, compilation);
		if (known != null)
			return {index: index, passed: known.passed, output: known.output};
		if (compilation.status != 0) {
			return {
				index: index,
				passed: false,
				output: compilation.output + 'FAIL: ${runName(run)} failed to compile\n'
			};
		}
		var execution = finishCommand(startProgram(output), PROGRAM_TIMEOUT_SECONDS);
		if (execution.status != test.expectedExit) {
			return {
				index: index,
				passed: false,
				output: compilation.output + execution.output
					+ 'FAIL: ${runName(run)} expected exit ${test.expectedExit}, got ${execution.status}\n'
			};
		}
		return {
			index: index,
			passed: true,
			output: compilation.output + execution.output
				+ 'PASS: ${runName(run)} source compiled and executed (exit ${test.expectedExit})\n'
		};
	}

	static inline final DEFAULT_PROCESS_TIMEOUT_SECONDS = 600.0;
	static inline final PROGRAM_TIMEOUT_SECONDS = 180.0;

	/** How long a killed process may take to close its output, and how often a reader checks whether to give up. */
	static inline final KILLED_DRAIN_SECONDS = 5.0;
	static inline final STOP_CHECK_SECONDS = 0.1;

	function runCommand(command:String, arguments:Array<String>):CommandResult {
		return finishCommand(ProcessStatus.start(command, arguments));
	}

	function finishCommand(process:Child, timeoutSeconds:Float = DEFAULT_PROCESS_TIMEOUT_SECONDS):CommandResult
		return drain(process, timeoutSeconds).finish();

	/**
	 * Drains both of `process`'s streams from now until it exits. Reading one to its end while the process fills the other
	 * would wait forever once that pipe is full (on Windows a pipe holds 4 KB), and so would a process started alongside
	 * others whose streams are read only when the driver comes to collect it. Kills the process if it exceeds `timeoutSeconds`.
	 * The readers are joined before the process is closed: after a kill, a process it started may still hold the pipes open.
	 */
	static function drain(process:Child, timeoutSeconds:Float = DEFAULT_PROCESS_TIMEOUT_SECONDS):RunningCommand {
		var stdout = "", stderr = "", drained = new Semaphore(), stop = new AtomicBool(false);
		var deadline = Clock.unixTime() + timeoutSeconds;
		var outputReader = Thread.spawn("test", () -> {
			stdout = try readOutput(process.stdout, stop) catch (_:Exception) "";
			drained.release();
		});
		var errorReader = Thread.spawn("test", () -> {
			stderr = try readOutput(process.stderr, stop) catch (_:Exception) "";
			drained.release();
		});
		return {finish: () -> {
			var finished = 0;
			while (finished < 2) {
				var remaining = deadline - Clock.unixTime();
				if (!drained.tryAcquire(remaining > 0 ? remaining : 0))
					break;
				finished++;
			}
			var timedOut = finished < 2;
			if (timedOut) {
				try
					process.kill()
				catch (_:Exception) {}
				var drainDeadline = Clock.unixTime() + KILLED_DRAIN_SECONDS;
				while (finished < 2) {
					var remaining = drainDeadline - Clock.unixTime();
					if (!drained.tryAcquire(remaining > 0 ? remaining : 0))
						break;
					finished++;
				}
				stop.store(true);
			}
			outputReader.join();
			errorReader.join();
			if (timedOut) {
				process.close();
				return {
					status: 124,
					output: stdout + stderr
						+ '\nTIMEOUT: test process exceeded ${Math.trunc(timeoutSeconds)}s and was killed\n'
				};
			}
			var status = ProcessStatus.wait(process);
			process.close();
			{
				status: status,
				output: stdout + stderr
			};
		}
		};
	}

	/** Everything `stream` holds up to its end, or up to when `stop` is set; a read that fails ends it too. */
	static function readOutput(piped:Null<ChildOutput>, stop:AtomicBool):String {
		var stream = piped ?? throw new Exception("The child's output is not piped");
		var chunk = Bytes.alloc(16384), output = new BytesBuffer();
		while (!stop.load())
			switch stream.readWithin(STOP_CHECK_SECONDS, chunk) {
				case Ok(count) if (count > 0):
					output.addBytes(chunk, 0, count);
				case Err(TimedOut):
				case _:
					break;
			}
		return output.getBytes().toString();
	}

	/** The test main the source-location case runs, which `buildMains` must be given. */
	public static inline final SOURCE_LOCATION_MAIN = "SourceLocationMain";

	public function runSourceLocation():Bool {
		var initialOutput = Paths.join([root, "out", "source-location-initial.hl"]);
		var editedOutput = Paths.join([root, "out", "source-location-edited.hl"]);
		var setup = runMain(SOURCE_LOCATION_MAIN, [initialOutput, editedOutput]);
		if (setup.status != 0) {
			Console.writeError(setup.output + "FAIL: source-location setup failed\n");
			return false;
		}
		for (fixture in [{output: initialOutput, expected: 3}, {output: editedOutput, expected: 4}]) {
			var status = ProcessStatus.run(hl, [fixture.output]);
			if (status != fixture.expected) {
				Console.writeError('FAIL: source-location expected line ${fixture.expected}, got $status\n');
				return false;
			}
		}
		println("PASS: SourceLocation call-site lines refresh after source edits");
		return true;
	}

	function configureRuntimeLibraryPath():Void {
		// "out" is relative, so a run finds the out of the directory it starts in first; the checkout's own out follows, for a
		// program a test starts in another directory (a watched app in its project).
		var sdk = Environment.variable("HAXEON_SDK");
		var paths = ["out", Paths.join([root, "out"])];
		if (sdk != null && sdk != "")
			paths.push(Paths.join([sdk, "bin"]));
		var variable = HostSystem.systemName() == "Windows"
			? "PATH" : (HostSystem.systemName() == "Mac" ? "DYLD_LIBRARY_PATH" : "LD_LIBRARY_PATH");
		var existing = Environment.variable(variable);
		if (existing != null && existing != "")
			paths.push(existing);
		Environment.setVariable(variable, paths.join(HostSystem.systemName() == "Windows" ? ";" : ":"));
	}

	function resolveArguments(output:String, arguments:Array<String>):Array<String> {
		return [
			for (argument in arguments)
				argument.split("{root}").join(root).split("{output}").join(output)
		];
	}
}

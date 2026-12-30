import compiler.core.Paths;
import driver.MainWorkers;
import driver.NamedMains;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import runtime.ValueText;
import std.Exception;
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.time.Clock;

/**
 * The test driver's workers run many mains in one process (`MainWorkers`): a main that throws, exits, crashes or never ends fails
 * alone, with what it wrote, and the next one runs; so does one that returns with the environment or the working directory changed.
 * What a main leaves in them, or in `out`, is gone for the next one.
 */
class MainWorkersMain {
	/** Set in this program when it is the worker of its own test. */
	static inline final PROBES = "HAXEON_MAIN_WORKERS_PROBES";

	static inline final LEFT = "HAXEON_MAIN_WORKERS_LEFT";

	/** Another number in each process that runs this program. */
	static final process = SystemRandom.next(0x3fffffff);

	static function main():Void {
		if (Environment.variable(PROBES) == "1") {
			NamedMains.run(probe);
			return;
		}
		Environment.setVariable(PROBES, "1");
		var root = Files.workingDirectory().toString(),
			workers = new MainWorkers(root, Environment.executablePath().toString(),
				Environment.programPath().toString());
		function expect(name:String, status:Int, texts:Array<String>, seconds:Float = 60):Void {
			var outcome = workers.run(name, seconds);
			if (outcome.status != status)
				throw new Exception('$name: expected status $status, got ${outcome.status}: ${outcome.output}');
			for (text in texts)
				if (!outcome.output.contains(text))
					throw new Exception('$name: its output lacks "$text": ${outcome.output}');
		}
		var first = processOf(workers);
		if (processOf(workers) != first)
			throw new Exception("two mains that returned ran in two processes");
		expect("write", 0, ["to stdout, no line break", "to stderr, no line break"]);
		expect("disturb", 0, []);
		expect("undisturbed", 0, []);
		if (processOf(workers) != first)
			throw new Exception("a main that returned ended its worker");
		for (leak in ["leak-variable", "leak-directory"]) {
			expect(leak, 1, [
				"left the process changed",
				leak == "leak-variable" ? '$LEFT added' : "the working directory"
			]);
			expect("undisturbed", 0, []);
		}
		expect("throw", 1, ["before the throw", "thrown by a main", "ran in a worker after"]);
		expect("write", 0, ["to stdout, no line break"]);
		expect("exit", 3, ["before the exit"]);
		expect("exit-0", 0, ["before the exit"]);
		expect("write", 0, ["to stdout, no line break"]);
		expect("hang", 124, ["before the hang", "TIMEOUT: hang exceeded 2s"], 2);
		expect("undisturbed", 0, []);
		if (HostSystem.systemName() != "Windows")
			expect("crash", 137, ["before the crash"]);
		expect("write", 0, ["to stdout, no line break"]);
		workers.close();
		println("PASS: a main that fails in a worker fails alone, and leaves nothing for the next one");
	}

	/** The process an idle worker runs in. */
	static function processOf(workers:MainWorkers):String
		return workers.run("process", 60).output;

	static function probe(name:String):Void
		switch name {
			case "process": Console.write(ValueText.of(process));
			case "write":
				Console.write("to stdout, no line break");
				Console.writeError("to stderr, no line break");
			case "disturb":
				HostFiles.writeText("out/main-workers-left", "");
				HostFiles.createDirectory("out/main-workers-left-directory/nested");
			case "leak-variable": Environment.setVariable(LEFT, "1");
			case "leak-directory": _ = Files.setWorkingDirectory(Path.of("out")).unwrap();
			case "undisturbed":
				if (!HostFiles.exists("src"))
					throw new Exception('the working directory is still ${Files.workingDirectory().toString()}');
				if (Environment.variable(LEFT) != null)
					throw new Exception("the environment variable is still set");
				// On Windows workers run in the tree itself, which nothing cleans.
				if (HostSystem.systemName() != "Windows")
					for (left in ["main-workers-left", "main-workers-left-directory"])
						if (HostFiles.exists(Paths.join(["out", left])))
							throw new Exception('out/$left is still there');
			case "throw":
				println("before the throw");
				throw new Exception("thrown by a main");
			case "exit" | "exit-0":
				println("before the exit");
				Console.flush();
				Environment.exit(name == "exit" ? 3 : 0);
			case "hang":
				println("before the hang");
				Console.flush();
				Clock.sleep(600);
			case "crash":
				println("before the crash");
				Console.flush();
				ProcessStatus.run("sh", ["-c", "kill -9 $PPID"]);
			case _: throw new Exception('no probe $name');
		}
}

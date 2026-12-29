import driver.MainWorkers;
import driver.NamedMains;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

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
	static final process = Std.random(0x3fffffff);

	static function main():Void {
		if (Sys.getEnv(PROBES) == "1") {
			NamedMains.run(probe);
			return;
		}
		Sys.putEnv(PROBES, "1");
		var root = Sys.getCwd(),
			workers = new MainWorkers(root, Sys.executablePath(), Sys.programPath());
		function expect(name:String, status:Int, texts:Array<String>, seconds:Float = 60):Void {
			var outcome = workers.run(name, seconds);
			if (outcome.status != status)
				throw new haxe.Exception('$name: expected status $status, got ${outcome.status}: ${outcome.output}');
			for (text in texts)
				if (outcome.output.indexOf(text) < 0)
					throw new haxe.Exception('$name: its output lacks "$text": ${outcome.output}');
		}
		var first = processOf(workers);
		if (processOf(workers) != first)
			throw new haxe.Exception("two mains that returned ran in two processes");
		expect("write", 0, ["to stdout, no line break", "to stderr, no line break"]);
		expect("disturb", 0, []);
		expect("undisturbed", 0, []);
		if (processOf(workers) != first)
			throw new haxe.Exception("a main that returned ended its worker");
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
		if (Sys.systemName() != "Windows")
			expect("crash", 137, ["before the crash"]);
		expect("write", 0, ["to stdout, no line break"]);
		workers.close();
		Sys.println("PASS: a main that fails in a worker fails alone, and leaves nothing for the next one");
	}

	/** The process an idle worker runs in. */
	static function processOf(workers:MainWorkers):String
		return workers.run("process", 60).output;

	static function probe(name:String):Void
		switch name {
			case "process": Sys.print(Std.string(process));
			case "write":
				Sys.print("to stdout, no line break");
				Sys.stderr().writeString("to stderr, no line break");
			case "disturb":
				File.saveContent("out/main-workers-left", "");
				FileSystem.createDirectory("out/main-workers-left-directory/nested");
			case "leak-variable": Sys.putEnv(LEFT, "1");
			case "leak-directory": Sys.setCwd("out");
			case "undisturbed":
				if (!FileSystem.exists("src"))
					throw new haxe.Exception('the working directory is still ${Sys.getCwd()}');
				if (Sys.getEnv(LEFT) != null)
					throw new haxe.Exception("the environment variable is still set");
				// On Windows workers run in the tree itself, which nothing cleans.
				if (Sys.systemName() != "Windows")
					for (left in ["main-workers-left", "main-workers-left-directory"])
						if (FileSystem.exists(Path.join(["out", left])))
							throw new haxe.Exception('out/$left is still there');
			case "throw":
				Sys.println("before the throw");
				throw new haxe.Exception("thrown by a main");
			case "exit" | "exit-0":
				Sys.println("before the exit");
				Sys.stdout().flush();
				Sys.exit(name == "exit" ? 3 : 0);
			case "hang":
				Sys.println("before the hang");
				Sys.stdout().flush();
				Sys.sleep(600);
			case "crash":
				Sys.println("before the crash");
				Sys.stdout().flush();
				Sys.command("kill -9 $PPID");
			case _: throw new haxe.Exception('no probe $name');
		}
}

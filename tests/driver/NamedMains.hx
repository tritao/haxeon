package driver;

import haxe.io.Eof;
import haxe.io.Output;
import sys.io.Process;

/**
 * How the program that holds the test mains (`TestRunner.buildMains`) runs them: the one `VARIABLE` names, in a process of its own,
 * or, when it names `WORKER`, one after another as the driver names them (`MainWorkers`), so the VM loads and compiles the
 * program once for all of them.
 *
 * A worker reads lines from standard input: a token, then the name of each main to run. It answers for a main that returned by
 * writing the token to both of its output streams, after everything the main wrote. It has no arguments, as a main reads them.
 * A main that throws, or exits, ends the worker as it ends a process of its own, with the same report and exit code, and no
 * later main runs in a process a failed one left. A main that returns leaving the working directory or the environment changed
 * fails the same way (`isolate`).
 */
class NamedMains {
	/** The environment variable that names the main to run; set for a worker's mains too, for the programs they start. */
	static inline final VARIABLE = "HAXEON_NAMED_MAIN";

	/** What `VARIABLE` names instead of a main in a worker. */
	public static inline final WORKER = "--worker";

	/** Held while a process starts that reads `VARIABLE`, which is this process's until then. */
	static final starting = new sys.thread.Mutex();

	/** Starts, with `start`, a process that runs `name`: a main, or `WORKER`. */
	public static function start(name:String, start:Void->Process):Process {
		starting.acquire();
		try {
			Sys.putEnv(VARIABLE, name);
			var process = start();
			starting.release();
			return process;
		} catch (error:haxe.Exception) {
			starting.release();
			throw error;
		}
	}

	/** Runs what the process was started for; `main` runs the main of a name. */
	public static function run(main:String->Void):Void {
		var name = Sys.getEnv(VARIABLE) ?? throw new haxe.Exception('$VARIABLE names no main');
		if (name == WORKER)
			serve(main);
		else
			main(name);
	}

	static function serve(main:String->Void):Void {
		var requests = Sys.stdin(),
			token = requests.readLine();
		while (true) {
			var name:Null<String> = try requests.readLine() catch (_:Eof) null;
			if (name == null)
				return;
			Sys.putEnv(VARIABLE, name);
			isolate(name, main);
			answer(Sys.stdout(), token);
			answer(Sys.stderr(), token);
		}
	}

	/**
	 * Runs the main `name`, then puts back the working directory and the environment it started with, whether it returned or
	 * threw. One that returns with either changed fails, naming what it left: the next main would have run in it, and the same
	 * main in a process of its own leaves nobody to notice.
	 */
	static function isolate(name:String, main:String->Void):Void {
		var directory = Sys.getCwd(), environment = Sys.environment();
		try {
			main(name);
		} catch (error:haxe.Exception) {
			restore(directory, environment);
			throw error;
		}
		var leaked = restore(directory, environment);
		if (leaked.length > 0)
			throw new haxe.Exception('$name left the process changed: ${leaked.join(", ")}; a main restores what it sets');
	}

	static function answer(stream:Output, token:String):Void {
		stream.writeString(token);
		stream.flush();
	}

	/**
	 * Gives the process the working directory `directory`, and every environment variable the value it has in `environment`,
	 * removing those it does not have. Returns what differed; values are not named, as an environment holds secrets.
	 */
	static function restore(directory:String, environment:Map<String, String>):Array<String> {
		var changed:Array<String> = [];
		var cwd:Null<String> = try Sys.getCwd() catch (_:haxe.Exception) null;
		if (cwd != directory) {
			changed.push('the working directory (now ${cwd ?? "removed"})');
			Sys.setCwd(directory);
		}
		var current = Sys.environment();
		for (name => value in environment)
			if (current.get(name) != value) {
				changed.push('$name ${current.exists(name) ? "changed" : "removed"}');
				Sys.putEnv(name, value);
			}
		for (name in current.keys())
			if (!environment.exists(name)) {
				changed.push('$name added');
				removeVariable(name);
			}
		return changed;
	}

	/**
	 * Takes what the variables `names` are now, and returns what puts them back: each to its value, or gone when it had none,
	 * which setting it to "" would not do. A main that sets variables calls the result before it returns.
	 */
	public static function keeping(names:Array<String>):Void->Void {
		var environment = Sys.environment(),
			values:Array<Null<String>> = [for (name in names) valueOf(environment, name)];
		return () -> for (index => name in names) {
			var value = values[index];
			if (value == null)
				removeVariable(name);
			else
				Sys.putEnv(name, value);
		};
	}

	/** The value of `name` in `environment`. Windows ignores the case of names, and calls `PATH` `Path`. */
	static function valueOf(environment:Map<String, String>, name:String):Null<String> {
		if (Sys.systemName() != "Windows")
			return environment.get(name);
		var wanted = name.toUpperCase();
		for (key => value in environment)
			if (key.toUpperCase() == wanted)
				return value;
		return null;
	}

	static function removeVariable(name:String):Void {
		#if haxeon
		std.process.Environment.removeVariable(name);
		#else
		Sys.putEnv(name, null);
		#end
	}
}

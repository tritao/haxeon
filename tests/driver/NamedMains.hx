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
 * Nothing else is caught here: a main that throws, or exits, ends the worker as it ends a process of its own, with the same
 * report and exit code, and no later main runs in a process a failed one left.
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
			directory = Sys.getCwd(),
			environment = Sys.environment(),
			token = requests.readLine();
		while (true) {
			var name:Null<String> = try requests.readLine() catch (_:Eof) null;
			if (name == null)
				return;
			Sys.putEnv(VARIABLE, name);
			main(name);
			Sys.setCwd(directory);
			restoreEnvironment(environment);
			answer(Sys.stdout(), token);
			answer(Sys.stderr(), token);
		}
	}

	static function answer(stream:Output, token:String):Void {
		stream.writeString(token);
		stream.flush();
	}

	/** Gives every environment variable the value it has in `environment`, and removes those it does not have. */
	static function restoreEnvironment(environment:Map<String, String>):Void {
		var current = Sys.environment();
		for (name => value in environment)
			if (current.get(name) != value)
				Sys.putEnv(name, value);
		for (name in current.keys())
			if (!environment.exists(name))
				removeVariable(name);
	}

	static function removeVariable(name:String):Void {
		#if haxeon
		std.process.Environment.removeVariable(name);
		#else
		Sys.putEnv(name, null);
		#end
	}
}

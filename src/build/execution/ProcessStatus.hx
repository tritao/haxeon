package build.execution;

import sys.io.Process;

/** The exit status of a child process. */
class ProcessStatus {
	/** Waits for `process` to end and returns its exit code: a blocking `exitCode()`, which always has one. */
	public static function wait(process:Process):Int
		return process.exitCode() ?? throw new haxe.Exception("A process waited for has no exit code");

	/**
	 * Runs `program` with `arguments` in this process's directory and standard streams, waits for it and returns its exit
	 * code: 128 plus the signal's number when a signal ended it, as a shell reports it; 127 when it cannot be found, and 126
	 * when it cannot be started for another reason, after saying why on the standard error.
	 *
	 * Each argument reaches the program exactly as given, with no shell in between, so nothing needs quoting and the arguments
	 * are bounded only by the system's limit on a program's arguments (on Linux, ARG_MAX for all of them together), not by
	 * what one shell command line may hold (128 KB on Linux, which `Sys.command` with arguments is limited to, since it
	 * joins them into the command line of `/bin/sh -c`).
	 *
	 * It runs in `cwd` and with `environment`'s variables over this process's, when given.
	 *
	 * Built with stock Haxe (the bootstrap), which has no `std.process`, it runs through `Sys.command`; nothing the bootstrap
	 * runs passes long arguments.
	 */
	public static function run(program:String, arguments:Array<String>, ?cwd:String,
			?environment:Map<String, String>):Int {
		// The program writes to the same streams directly, so what this process printed goes first.
		Sys.stdout().flush();
		Sys.stderr().flush();
		#if haxeon
		var command = new std.process.Command(program).args(arguments);
		if (cwd != null)
			command.directory(cwd);
		if (environment != null)
			for (name => value in environment)
				command.env(name, value);
		return switch command.status() {
			case Ok(Exited(code)): code;
			case Ok(Signaled(signal)): 128 + signal;
			case Err(error):
				Sys.stderr().writeString('Could not start $program: ${error.describe()}\n');
				error.match(NotFound) ? 127 : 126;
		}
		#else
		var previous = Sys.getCwd();
		if (environment != null)
			for (name => value in environment)
				Sys.putEnv(name, value);
		if (cwd != null)
			Sys.setCwd(cwd);
		var status = Sys.command(program, arguments);
		Sys.setCwd(previous);
		return status;
		#end
	}
}

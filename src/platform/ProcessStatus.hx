package platform;

import std.bytes.Bytes;
import std.io.Reader;
import std.process.Child;
import std.process.Command;

/** Child processes with piped streams, and their exit status. */
class ProcessStatus {
	/**
	 * Starts `command` with all three standard streams piped. Without `arguments` the command line goes to the system's shell.
	 * It runs in `cwd` and with `environment`'s variables over this process's, when given. Throws when the program cannot be
	 * started.
	 */
	public static function start(command:String, ?arguments:Array<String>, ?cwd:String,
			?environment:Map<String, String>):Child {
		var launch = arguments == null ? Command.shell(command) : new Command(command).args(arguments);
		configure(launch, cwd, environment);
		return switch launch.stdin(Pipe).stdout(Pipe).stderr(Pipe).spawn() {
			case Ok(child): child;
			case Err(error): throw Exception('Process creation failure : $command: ${error.describe()}');
		}
	}

	/** The piped standard output of a `start`ed child. */
	public static function output(child:Child):Reader
		return child.stdout ?? throw Exception("The child's standard output is not piped");

	/** The piped standard error of a `start`ed child. */
	public static function errors(child:Child):Reader
		return child.stderr ?? throw Exception("The child's standard error is not piped");

	/** Everything `stream` holds up to its end; throws when it cannot be read. */
	public static function readAll(stream:Reader):Bytes
		return switch stream.readAll() {
			case Ok(bytes): bytes;
			case Err(error): throw Exception(error.describe());
		}

	/** Waits for `child` to end and returns its exit code: 128 plus the signal's number when a signal ended it. */
	public static function wait(child:Child):Int
		return switch child.wait() {
			case Ok(status): status.exitCode();
			case Err(error): throw Exception("Process wait failure : " + error.describe());
		}

	/** The exit code of `child` as `wait` gives it, or null while it still runs. */
	public static function poll(child:Child):Null<Int> {
		var status = child.exitStatus();
		return status == null ? null : status.exitCode();
	}

	/** Gives `command` the working directory `cwd` and `environment`'s variables, those that are given. */
	public static function configure(command:Command, cwd:Null<String>, environment:Null<Map<String, String>>):Void {
		if (cwd != null && cwd != "")
			command.directory(cwd);
		if (environment != null)
			for (name => value in environment)
				command.env(name, value);
	}

	/**
	 * Runs `program` with `arguments` in this process's directory and standard streams, waits for it and returns its exit
	 * code: 128 plus the signal's number when a signal ended it, as a shell reports it; 127 when it cannot be found, and 126
	 * when it cannot be started for another reason, after saying why on the standard error.
	 *
	 * Each argument reaches the program exactly as given, with no shell in between, so nothing needs quoting and the arguments
	 * are bounded only by the system's limit on a program's arguments (on Linux, ARG_MAX for all of them together), not by
	 * what one shell command line may hold (128 KB on Linux, which a shell command with arguments is limited to, since it
	 * joins them into the command line of `/bin/sh -c`).
	 *
	 * It runs in `cwd` and with `environment`'s variables over this process's, when given.
	 */
	public static function run(program:String, arguments:Array<String>, ?cwd:String,
			?environment:Map<String, String>):Int {
		// The program writes to the same streams directly, so what this process printed goes first.
		Console.flush();
		Console.flushError();
		var command = new Command(program).args(arguments);
		configure(command, cwd, environment);
		return switch command.status() {
			case Ok(status): status.exitCode();
			case Err(error):
				Console.writeError('Could not start $program: ${error.describe()}\n');
				error.match(NotFound) ? 127 : 126;
		}
	}
}

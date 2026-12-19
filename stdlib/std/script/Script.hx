package std.script;

#if wasm
#error "std.script.Script is not available on Wasm: it runs programs, which a Wasm module cannot start"
#end
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.fs.EntryKind;
import std.fs.FileHandle;
import std.fs.Files;
import std.fs.OpenMode;
import std.fs.Path;
import std.io.IoError;
import std.io.Stdio;
import std.io.Writer;
import std.process.Child;
import std.process.ChildOutput;
import std.process.Command;
import std.process.Environment;
import std.process.OperatingSystem;
import std.time.Clock;
import std.time.Instant;

/** How `Script.run` starts a program. */
typedef ScriptRunOptions = {
	/** The program's working directory; the script's own by default. */
	var ?cwd:String;

	/** Variables set for the program, over those it inherits. */
	var ?env:Map<String, String>;

	/** A file that receives the program's standard output and error, instead of passing them through. */
	var ?log:String;

	/** Seconds after which the program is asked to stop; its status is then 124, as coreutils' `timeout` answers. */
	var ?timeout:Float;
}

/** One program for `Script.runAll`: what `Script.run` takes. */
typedef ScriptJob = {
	final command:String;
	final ?arguments:Array<String>;
	final ?options:ScriptRunOptions;
}

/**
 * What shell scripts make short, for Haxe scripts run with `haxeon script.hx` (tools.ScriptRun): running programs and
 * checking their status, capturing their output, and the small file chores around them. Programs are started directly, never
 * through a shell, so arguments need no quoting and a script runs the same on every platform.
 */
class Script {
	/** The running script's file: `haxeon script.hx` names it in HAXEON_SCRIPT. */
	public static function path():String {
		var value = Environment.variable("HAXEON_SCRIPT");
		if (value == null || value.isEmpty())
			fail("std.script.Script.path(): not running as a script (haxeon script.hx)");
		return value;
	}

	/** The directory of the running script's file. */
	public static function directory():String {
		var parent = Path.of(path()).parent();
		return parent == null ? "" : parent.toString();
	}

	/** The HashLink VM that runs scripts, from the haxeon command that started this one. */
	public static function vm():String
		return program("hl");

	/** The haxeon command that started this script. */
	public static function haxeon():String
		return program("haxeon");

	/** Runs `command` and returns its exit status. Its output passes through, or goes to `options.log`. */
	public static function run(command:String, ?arguments:Array<String>, ?options:ScriptRunOptions):Int
		return runAll([{command: command, arguments: arguments, options: options}], 1)[0];

	/**
	 * Runs `jobs` with up to `parallel` at a time and returns their exit statuses, in their order. Each one's output goes to
	 * its `options.log`, or passes through, interleaved with the others', without one.
	 */
	@:noWarning("catch-dynamic", "throw-non-exception")
	public static function runAll(jobs:Array<ScriptJob>, parallel:Int):Array<Int> {
		var statuses = [for (_ in jobs) -1], running:Array<{index:Int, program:RunningProgram}> = [], next = 0;
		try {
			while (next < jobs.length || running.length > 0) {
				while (running.length < (parallel < 1 ? 1 : parallel) && next < jobs.length) {
					var job = jobs[next];
					running.push({index: next, program: new RunningProgram(job.command, job.arguments, job.options)});
					next++;
				}
				var moved = false;
				for (entry in running.copy())
					if (entry.program.step())
						moved = true;
					else {
						var status = entry.program.exitStatus();
						if (status >= 0) {
							statuses[entry.index] = status;
							entry.program.close();
							running.remove(entry);
							moved = true;
						}
					}
				if (!moved)
					Clock.sleep(0.002);
			}
		} catch (error:Dynamic) {
			for (entry in running)
				entry.program.close();
			throw error;
		}
		return statuses;
	}

	/** How many programs a script runs at once: `TEST_JOBS`, or `fallback`. */
	public static function jobs(fallback:Int):Int {
		var configured = Environment.variable("TEST_JOBS");
		if (configured == null)
			return fallback;
		return switch Int.parse(configured.trim()) {
			case Ok(parsed) if (parsed >= 1): parsed;
			case _: fallback;
		};
	}

	/** As `run`, and stops the script when the status is not 0. */
	public static function check(command:String, ?arguments:Array<String>, ?options:ScriptRunOptions):Void {
		var status = run(command, arguments, options);
		if (status != 0)
			fail('${describe(command, arguments)} exited with status $status'
				+ (options != null && options.log != null ? '; its output is in ${options.log}' : ""));
	}

	/** Runs `command` and returns its standard output; its standard error passes through. Stops the script on a status other than 0. */
	public static function output(command:String, ?arguments:Array<String>, ?options:ScriptRunOptions):String {
		var captured = new BufferWriter(),
			status = new RunningProgram(command, arguments, options, captured).finish(),
			text = captured.getBytes().toString();
		if (status != 0)
			fail('${describe(command, arguments)} exited with status $status');
		if (text.endsWith("\r\n")) {
			var beforeLf = text.indexBefore(text.endIndex());
			return text.slice(text.startIndex(), text.indexBefore(beforeLf));
		}
		if (text.endsWith("\n"))
			return text.slice(text.startIndex(), text.indexBefore(text.endIndex()));
		return text;
	}

	/** Prints `message` to standard error and ends the script with `status`. */
	@:noReturn public static function fail(message:String, status:Int = 1):Void {
		var stderr = Stdio.stderr();
		_ = stderr.writeText(message + "\n");
		_ = stderr.flush();
		Environment.exit(status);
		throw new Exception(message);
	}

	/** The last `count` lines of a text file, or nothing when it does not exist. */
	public static function tail(file:String, count:Int):String {
		var text = switch Files.readText(Path.of(file)) {
			case Ok(content): content;
			case Err(_): return "";
		};
		var lines = text.split("\n");
		if (lines.length > 0 && lines[lines.length - 1].isEmpty())
			lines.pop();
		return lines.slice(lines.length > count ? lines.length - count : 0).join("\n");
	}

	/** The files under `directory` whose names end in `suffix`, as paths relative to it with `/`, sorted by their bytes. */
	public static function files(directory:String, suffix:String):Array<String> {
		var result = [];
		collect(Path.of(directory), "", suffix, result);
		result.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
		return result;
	}

	/** Whether two files exist and have the same bytes. */
	public static function sameContent(left:String, right:String):Bool
		return switch [Files.read(Path.of(left)), Files.read(Path.of(right))] {
			case [Ok(leftBytes), Ok(rightBytes)]: leftBytes.compare(rightBytes) == 0;
			case _: false;
		};

	static function collect(directory:Path, prefix:String, suffix:String, result:Array<String>):Void {
		var entries = switch Files.list(directory) {
			case Ok(listed): listed;
			case Err(error): throw new Exception('could not list $directory: ${error.describe()}');
		};
		for (entry in entries) {
			var full = directory.join(entry.name), relative = prefix.isEmpty() ? entry.name : prefix + "/" + entry.name;
			var isDir = entry.kind == EntryKind.Directory
				|| (entry.kind == EntryKind.SymbolicLink && switch Files.metadata(full) {
					case Ok(meta): meta.kind == EntryKind.Directory;
					case Err(_): false;
				});
			if (isDir)
				collect(full, relative, suffix, result);
			else if (entry.name.endsWith(suffix))
				result.push(relative);
		}
	}

	/** A program in the bin of the SDK of the haxeon command that started this script (`HAXEON_SDK`). */
	static function program(name:String):String {
		var sdk = Environment.variable("HAXEON_SDK");
		if (sdk == null || sdk.isEmpty())
			fail('std.script.Script: HAXEON_SDK is not set; run the script with haxeon');
		return Path.of(sdk).join("bin").join(Environment.operatingSystem() == OperatingSystem.Windows
			? name + ".exe" : name)
			.toString();
	}

	static function describe(command:String, arguments:Null<Array<String>>):String
		return [command].concat(arguments == null ? [] : arguments).join(" ");
}

/** Captures written bytes in memory for `Script.output`. */
private class BufferWriter implements Writer {
	final buffer = new BytesBuffer();

	public function new() {}

	function writeRange(bytes:Bytes, offset:Int, length:Int):Result<Void, IoError> {
		buffer.addBytes(bytes, offset, length);
		return Ok();
	}

	public function getBytes():Bytes
		return buffer.getBytes();
}

/**
 * A started program whose two pipes are copied as they produce: to `options.log`, to `out` for standard output when given,
 * or through to the script's own.
 */
private class RunningProgram {
	final process:Child;
	final log:Null<FileHandle>;
	final out:Writer;
	final err:Writer;
	final buffer = Bytes.alloc(65536);
	final deadline:Null<Instant>;
	var outOpen = true;
	var errOpen = true;
	var timedOut = false;

	public function new(command:String, arguments:Null<Array<String>>, options:Null<ScriptRunOptions>, ?out:Writer) {
		// Its own group, so stopping it at its deadline stops what it started too; no input, so it never waits for any.
		var launch = new Command(command).args(arguments == null ? [] : arguments).stdin(Discard).stdout(Pipe)
			.stderr(Pipe).group();
		if (options != null && options.cwd != null)
			launch.directory(options.cwd);
		if (options != null && options.env != null)
			for (key => value in options.env)
				launch.env(key, value);
		var logFile:Null<FileHandle> = null;
		if (options != null && options.log != null)
			logFile = switch FileHandle.open(Path.of(options.log), OpenMode.Write) {
				case Ok(handle): handle;
				case Err(error): throw new Exception('could not open ${options.log}: ${error.describe()}');
			};
		log = logFile;
		this.out = out != null ? out : logFile != null ? logFile : Stdio.stdout();
		err = logFile != null ? logFile : Stdio.stderr();
		var timeout = options == null ? null : options.timeout;
		deadline = timeout == null ? null : Instant.now().after(timeout);
		process = switch launch.spawn() {
			case Ok(started): started;
			case Err(error):
				if (logFile != null)
					logFile.dispose();
				throw new Exception('$launch could not be started: ${error.describe()}');
		};
	}

	/** Copies what the pipes have ready; whether anything moved. False once both are drained. */
	public function step():Bool {
		if (!timedOut && deadline != null && !Instant.now().isBefore(deadline)) {
			timedOut = true;
			process.terminate();
		}
		var moved = false;
		if (outOpen)
			switch copy(process.stdout, out) {
				case 0: outOpen = false;
				case -1:
				case _: moved = true;
			}
		if (errOpen)
			switch copy(process.stderr, err) {
				case 0: errOpen = false;
				case -1:
				case _: moved = true;
			}
		return moved;
	}

	/** Copies what `stream` has ready to `target`: how many bytes, 0 at its end, -1 when none were ready. */
	function copy(stream:Null<ChildOutput>, target:Writer):Int {
		if (stream == null)
			return 0;
		return switch stream.readWithin(0, buffer, 0, buffer.length) {
			case Ok(0): 0;
			case Ok(read):
				switch target.write(buffer, 0, read) {
					case Ok():
					case Err(error): throw new Exception('writing a program\'s output failed: ${error.describe()}');
				}
				_ = target.flush();
				read;
			case Err(TimedOut): -1;
			case Err(error): throw new Exception('reading a program\'s output failed: ${error.describe()}');
		}
	}

	/** The exit status once both pipes are drained and the program has exited, else -1; 124 when it was stopped at its deadline. */
	public function exitStatus():Int {
		if (outOpen || errOpen)
			return -1;
		var status = switch process.exitStatus() {
			case null: -1;
			case Exited(code): code;
			case Signaled(signal): 128 + signal;
		};
		return status >= 0 && timedOut ? 124 : status;
	}

	/** Copies the pipes until the program exits, closes it and returns its status. */
	@:noWarning("catch-dynamic", "throw-non-exception")
	public function finish():Int {
		try {
			var status = -1;
			while (status < 0) {
				if (!step())
					Clock.sleep(0.002);
				status = exitStatus();
			}
			close();
			return status;
		} catch (error:Dynamic) {
			close();
			throw error;
		}
	}

	/** Releases the program and closes its log. */
	public function close():Void {
		process.close();
		_ = out.flush();
		_ = err.flush();
		if (log != null)
			log.dispose();
	}
}

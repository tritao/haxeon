package platform;

import compiler.core.InternalError;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.io.Stdio;
import std.io.Writer;
import std.process.Child;
import std.process.ChildOutput;
import std.process.Command;
import std.process.Environment;
import std.process.PipePump;

/** The only build-layer boundary that starts external processes. */
class ProcessRunner {
	static final emptyBytes = Bytes.alloc(0);

	/** Sets each of `updates` in this process's environment, which the processes it starts afterwards inherit. */
	public static function applyEnvironment(updates:Map<String, String>):Void {
		if (updates != null)
			for (name => value in updates)
				if (Environment.variable(name) != value)
					Environment.setVariable(name, value);
	}

	/**
	 * Runs a build step that otherwise has this process's standard streams (`ProcessStatus.run`). While progress goes to standard
	 * error (`BuildOutput.onStandardError`), so does what the step prints, and it gets none of the standard input, which is the
	 * launched program's.
	 */
	public static function runStep(command:String, arguments:Array<String>):Int
		return BuildOutput.onStandardError ? run(command, arguments, null, new Map())
			: ProcessStatus.run(command, arguments);

	public static function run(command:String, arguments:Array<String>, cwd:Null<String>,
			environment:Map<String, String>,
			forwardOutput:Bool = true):Int {
		var launched:Null<Child> = null;
		try
			launched = ProcessStatus.start(command, arguments, cwd, environment)
		catch (error:Exception)
			throw new InternalError('Could not start $command: ${error}');
		var process:Child = launched ?? throw new InternalError('Could not start $command');
		defer process.close();

		// A quiet build keeps what its processes print with its other lines, which it shows only if the build fails.
		var keep = forwardOutput && BuildOutput.capturing(),
			keptOutput = new BytesBuffer(),
			keptError = new BytesBuffer();
		var outputPump = copyOutput(process.stdout, keep ? keptOutput : null,
			!keep && forwardOutput ? BuildOutput.progress() : null);
		defer outputPump.stop();
		var errorPump = copyOutput(process.stderr, keep ? keptError : null,
			!keep && forwardOutput ? Stdio.stderr() : null);
		defer errorPump.stop();
		var status = ProcessStatus.wait(process);
		outputPump.join();
		errorPump.join();
		if (keep) {
			keepText(keptOutput, false);
			keepText(keptError, true);
		}
		return status;
	}

	/**
	 * Runs `command` to its end and captures stdout and stderr separately, draining both as they come.
	 * When `arguments` is null the command line runs through the system shell (`cmd /C` on Windows).
	 * With `timeoutSeconds > 0`, a child that does not finish in time is killed and reported with `timedOut = true` and status 124.
	 */
	public static function captureBytes(command:String, arguments:Null<Array<String>>, ?cwd:String,
			?timeoutSeconds:Float):{
				status:Int,
				stdout:Bytes,
				stderr:Bytes,
				timedOut:Bool,
				error:Null<String>
			} {
		var failure = "";
		try {
			var launch = arguments == null ? Command.shell(command) : new Command(command).args(arguments);
			ProcessStatus.configure(launch, cwd, null);
			switch launch.capture(timeoutSeconds != null && timeoutSeconds > 0 ? timeoutSeconds : -1.0) {
				case Ok(captured):
					var status = 1, timedOut = false;
					switch captured.outcome {
						case Ok(exited):
							status = exited.exitCode();
						case Err(TimedOut):
							status = 124;
							timedOut = true;
						case Err(_):
					}
					return {
						status: status,
						stdout: captured.stdout,
						stderr: captured.stderr,
						timedOut: timedOut,
						error: timedOut ? 'Timed out after ${timeoutSeconds}s running $command' : null
					};
				case Err(error):
					failure = 'Process creation failure : $command: ${error.describe()}';
			}
		} catch (error:Exception) {
			failure = '$error';
		}
		return {
			status: 127,
			stdout: emptyBytes,
			stderr: emptyBytes,
			timedOut: false,
			error: failure
		};
	}

	public static function capture(command:String, arguments:Null<Array<String>>,
			?timeoutSeconds:Float):{
				status:Int,
				output:String
			} {
		var result = captureBytes(command, arguments, null, timeoutSeconds);
		if (result.error != null)
			return {status: result.status, output: result.error};
		var stdout = result.stdout.length == 0 ? "" : result.stdout.toString(),
			stderr = result.stderr.length == 0 ? "" : result.stderr.toString();
		return {status: result.status, output: stderr.isEmpty() ? stdout : stdout + stderr};
	}

	/** Hands a kept stream to the build's output, which records it as it records its own lines. */
	static function keepText(output:BytesBuffer, error:Bool):Void {
		var text = output.getBytes().toString();
		if (text.endsWith("\n"))
			text = text.removeSuffix("\n");
		if (text == "")
			return;
		if (error)
			BuildOutput.error(text);
		else
			BuildOutput.line(text);
	}

	/**
	 * Drains `input` as it fills: into `kept` while the build keeps its output, else to `output` (recording it for the
	 * listener) when forwarding, else nowhere. A failure to pass it on does not stop the draining, which the child would
	 * stall on.
	 */
	static function copyOutput(input:Null<ChildOutput>, kept:Null<BytesBuffer>, output:Null<Writer>):PipePump {
		var stream = input ?? throw new InternalError("A child's output is not piped");
		return new PipePump(stream, (bytes, count) -> {
			try {
				if (kept != null)
					kept.addBytes(bytes, 0, count);
				else if (output != null) {
					HostFiles.written(output.write(bytes, 0, count));
					HostFiles.written(output.flush());
					OutputCapture.recordBytes(bytes, 0, count);
				}
			} catch (_:Exception) {}
		}, _ -> {});
	}

}

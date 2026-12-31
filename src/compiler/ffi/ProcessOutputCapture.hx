package compiler.ffi;

import compiler.core.InternalError;
import std.process.ChildCapture;
import std.process.Command;

typedef ProcessCaptureResult = {
	final stdout:String;
	final stderr:String;
	final stderrTruncated:Bool;
	final exitCode:Int;
}

/** Captures both subprocess streams, optionally capping retained diagnostic text. */
class ProcessOutputCapture {
	public static inline final defaultDiagnosticLimit = 64 * 1024;

	public static function capture(command:String, arguments:Array<String>, stderrLimit:Null<Int>,
			?timeoutSeconds:Float):ProcessCaptureResult {
		if (stderrLimit != null && stderrLimit < 0)
			throw new InternalError("Process stderr limit cannot be negative");
		if (timeoutSeconds != null && timeoutSeconds <= 0)
			throw new InternalError("Process timeout must be positive");
		var process = switch new Command(command).args(arguments).stdin(Pipe).stdout(Pipe).stderr(Pipe).spawn() {
			case Ok(child): child;
			case Err(error): throw Exception('Process creation failure : $command: ${error.describe()}');
		};
		var captured = new ChildCapture(process, timeoutSeconds ?? -1.0, stderrLimit ?? -1);
		var exitCode = 0, timedOut = false;
		switch captured.finish() {
			case Ok(Exited(code)):
				exitCode = code;
			case Ok(Signaled(signal)):
				exitCode = 128 + signal;
			case Err(TimedOut):
				timedOut = true;
			case Err(error):
				process.close();
				throw Exception("Process wait failure : " + error.describe());
		}
		process.close();

		if (timedOut)
			throw new InternalError('Process "$command" timed out after $timeoutSeconds seconds');
		if (captured.outputFailure != null)
			throw new InternalError('Could not read stdout from "$command": ${captured.outputFailure}');
		if (captured.errorFailure != null)
			throw new InternalError('Could not read stderr from "$command": ${captured.errorFailure}');
		return {
			stdout: captured.outputBytes().toString(),
			stderr: captured.errorBytes().toString(),
			stderrTruncated: captured.errorTruncated,
			exitCode: exitCode
		};
	}
}

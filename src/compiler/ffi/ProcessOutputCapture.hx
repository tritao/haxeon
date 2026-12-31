package compiler.ffi;

import compiler.core.InternalError;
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
		var launch = new Command(command).args(arguments);
		var captured = switch launch.capture(timeoutSeconds ?? -1.0, stderrLimit ?? -1) {
			case Ok(captured): captured;
			case Err(error): throw Exception('Process creation failure : $command: ${error.describe()}');
		};
		var exitCode = switch captured.outcome {
			case Ok(status): status.exitCode();
			case Err(TimedOut): throw new InternalError('Process "$command" timed out after $timeoutSeconds seconds');
			case Err(error): throw new InternalError('Could not capture the output of "$command": ${error.describe()}');
		};
		return {
			stdout: captured.stdout.toString(),
			stderr: captured.stderr.toString(),
			stderrTruncated: captured.stderrTruncated,
			exitCode: exitCode
		};
	}
}

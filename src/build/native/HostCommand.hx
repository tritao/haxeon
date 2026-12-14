package build.native;

import build.execution.ProcessRunner;
import haxe.io.Bytes;

/** Runs a short host command, such as a tool's version query, and reads what it printed. */
@:nullSafety(Strict)
class HostCommand {
	/** Default wall-clock cap for short host probes so a hung tool never stalls a build indefinitely. */
	static inline final DEFAULT_TIMEOUT_SECONDS:Float = 30.0;

	/**
	 * Standard output of a command that exited with status 0, or null when it failed, timed out, or could not start.
	 * With `arguments` null the command line goes to the shell (`cmd /C` on Windows). Standard error is drained
	 * concurrently through `ProcessRunner.captureBytes` so a noisy tool cannot deadlock its pipe.
	 */
	public static function output(command:String, arguments:Null<Array<String>>, ?cwd:String,
			timeoutSeconds:Float = DEFAULT_TIMEOUT_SECONDS):Null<Bytes> {
		var result = ProcessRunner.captureBytes(command, arguments, cwd, timeoutSeconds);
		return result.status == 0 && !result.timedOut && result.error == null ? result.stdout : null;
	}

	/** `output` as trimmed UTF-8 text without carriage returns. */
	public static function text(command:String, arguments:Null<Array<String>>, ?cwd:String,
			timeoutSeconds:Float = DEFAULT_TIMEOUT_SECONDS):Null<String> {
		var bytes = output(command, arguments, cwd, timeoutSeconds);
		if (bytes == null)
			return null;
		var text = bytes.toString();
		if (text.indexOf("\r") >= 0)
			text = StringTools.replace(text, "\r", "");
		return StringTools.trim(text);
	}
}

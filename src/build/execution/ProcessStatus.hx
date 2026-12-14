package build.execution;

import sys.io.Process;

/** The exit status of a child process. */
@:nullSafety(Strict)
class ProcessStatus {
	/** Waits for `process` to end and returns its exit code: a blocking `exitCode()`, which always has one. */
	public static function wait(process:Process):Int
		return process.exitCode() ?? throw new haxe.Exception("A process waited for has no exit code");
}

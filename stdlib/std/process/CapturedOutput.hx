package std.process;

#if wasm
#error "std.process is not available on Wasm: a Wasm module cannot start processes"
#end
import std.bytes.Bytes;

/**
 * What was read of a child, and how it ended: `Command.capture` and `Child.capture` answer it. Unlike `ProcessOutput`, it
 * holds what the child wrote also when it did not finish.
 */
class CapturedOutput {
	/** How the child exited, or why it has no exit status: `TimedOut`, or what failed reading it. It was then killed. */
	public final outcome:Result<ExitStatus, ProcessError>;

	/** What was read of its standard output. */
	public final stdout:Bytes;

	/** What was kept of its standard error. */
	public final stderr:Bytes;

	/** Whether its standard error held more than the limit the capture kept. */
	public final stderrTruncated:Bool;

	internal function new(outcome:Result<ExitStatus, ProcessError>, stdout:Bytes, stderr:Bytes, stderrTruncated:Bool) {
		this.outcome = outcome;
		this.stdout = stdout;
		this.stderr = stderr;
		this.stderrTruncated = stderrTruncated;
	}
}

package std.process;

#if wasm
#error "std.process is not available on Wasm: a Wasm module cannot start processes"
#end
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.process.ChildNatives;

/**
 * A running program, started by `Command.spawn`. Its piped streams are `stdin`, `stdout` and `stderr` (null for one
 * that was inherited or discarded). `wait` for it to exit, or `waitForOutput` to read what it writes as well.
 *
 * A child belongs to the `Child` that started it: `close` (or a `scoped` binding, or the collector) ends it if it still
 * runs, with what it started in its group, and reaps it, so no process outlives its owner by accident. A child started
 * `detached` is left running instead.
 */
class Child implements Disposable {
	var handle:Null<ChildHandle>;
	var status:Null<ExitStatus> = null;
	final scratch = Bytes.alloc(8);
	/** Whether `drain` has dropped standard error past its limit. */
	var errorCut = false;

	/** How long past a deadline an exited child's buffered output is still read, while more of it keeps coming. */
	static inline final OVERDUE_SECONDS = 0.5;

	/** The child's process id. */
	public final pid:Int;

	/** The child's standard input, when it is piped. */
	public final stdin:Null<ChildInput>;

	/** The child's standard output, when it is piped. */
	public final stdout:Null<ChildOutput>;

	/** The child's standard error, when it is piped. */
	public final stderr:Null<ChildOutput>;

	internal function new(handle:ChildHandle, input:Redirect, output:Redirect, error:Redirect) {
		this.handle = handle;
		pid = ChildNatives.pid(handle);
		stdin = input == Pipe ? ChildInput(this) : null;
		stdout = output == Pipe ? ChildOutput(this, false) : null;
		stderr = error == Pipe ? ChildOutput(this, true) : null;
	}

	/**
	 * Waits up to `timeoutSeconds` (negative: without limit) for the child to exit, and answers how it did; `TimedOut`
	 * when it still runs. Closes the child's input first, so a child reading it to its end can finish.
	 */
	public function wait(timeoutSeconds:Float = -1):Result<ExitStatus, ProcessError> {
		var known = status;
		if (known != null)
			return Ok(known);
		var input = stdin;
		if (input != null)
			input.close();
		var ready = ChildNatives.wait(live(), Readiness.Exit, ChildNatives.milliseconds(timeoutSeconds));
		if (ready < 0)
			return Err(ChildNatives.lastError());
		var exited = exitStatus();
		return exited == null ? Err(TimedOut) : Ok(exited);
	}

	/** How the child exited, without waiting: null while it runs. */
	public function exitStatus():Null<ExitStatus> {
		var known = status;
		if (known != null)
			return known;
		if (!ChildNatives.exitStatus(live(), scratch)) {
			if (ChildNatives.nativeError() != 0)
				throw Exception("the child process's exit could not be read: "
					+ ChildNatives.lastError().describe());
			return null;
		}
		var value = scratch.getInt32(4);
		var exited = scratch.getInt32(0) == 1 ? ExitStatus.Signaled(value) : ExitStatus.Exited(value);
		status = exited;
		return exited;
	}

	/**
	 * Closes the child's input, reads its piped output and error to their ends, and waits for it to exit, all within
	 * `timeoutSeconds` (negative: without limit). An output that is not piped is empty in the answer. On `TimedOut` the
	 * child still runs and what was read is lost; `capture` keeps it and ends the child.
	 */
	public function waitForOutput(timeoutSeconds:Float = -1):Result<ProcessOutput, ProcessError> {
		closeInput();
		var deadline = deadlineAfter(timeoutSeconds);
		var output = BytesBuffer(), error = BytesBuffer();
		try
			drain(deadline, output, error, -1);
		var exited = try wait(remaining(deadline));
		return Ok(ProcessOutput(exited, output.getBytes(), error.getBytes()));
	}

	/**
	 * Collects the child's piped output and error to their ends and waits for it to exit, within `timeoutSeconds`
	 * (negative: without limit), on the calling thread. Unlike `waitForOutput` it always answers what was read: when the
	 * time runs out, it kills the child, reads for up to `drainSeconds` more and answers `TimedOut` as its `outcome`, also
	 * when a process the child started still holds the pipes open. It does the same when a stream cannot be read. Of
	 * standard error at most `errorLimit` bytes are kept (negative: all of it); the rest is still read.
	 *
	 * For several children at once use `ChildCapture`; to use the bytes as they come, `PipePump`.
	 */
	public function capture(timeoutSeconds:Float = -1, errorLimit:Int = -1, drainSeconds:Float = 2.0):CapturedOutput {
		closeInput();
		var deadline = deadlineAfter(timeoutSeconds);
		var output = BytesBuffer(), error = BytesBuffer();
		errorCut = false;
		var outcome:Result<ExitStatus, ProcessError> = switch drain(deadline, output, error, errorLimit) {
			case Ok(): wait(remaining(deadline));
			case Err(failure): Err(failure);
		};
		if (outcome.match(Err(_))) {
			kill();
			// Reaps it, so that it does not stay a zombie while the pipes drain.
			_ = wait(0.15);
			// What it had written is still in the pipes. A stream this leaves open is held by another process.
			_ = drain(deadlineAfter(drainSeconds), output, error, errorLimit);
		}
		return CapturedOutput(outcome, output.getBytes(), error.getBytes(), errorCut);
	}

	/**
	 * Reads the piped streams into `output` and `error` until both end, waiting on this thread for whichever has bytes;
	 * `TimedOut` when `deadline` (negative: none) passes first. Of `error` at most `errorLimit` bytes are kept (negative:
	 * all), counting what it holds already, and `errorCut` records that more came.
	 */
	function drain(deadline:Float, output:BytesBuffer, error:BytesBuffer, errorLimit:Int):Result<Void, ProcessError> {
		var chunk = Bytes.alloc(16384);
		var outputOpen = stdout != null, errorOpen = stderr != null;
		while (outputOpen || errorOpen) {
			var held = live(), progressed = false;
			if (outputOpen) {
				var got = ChildNatives.readStdout(held, chunk, 0, chunk.length);
				if (got == -3)
					return Err(ChildNatives.lastError());
				if (got == -1)
					outputOpen = false;
				else if (got > 0) {
					output.addBytes(chunk, 0, got);
					progressed = true;
				}
			}
			if (errorOpen) {
				var got = ChildNatives.readStderr(held, chunk, 0, chunk.length);
				if (got == -3)
					return Err(ChildNatives.lastError());
				if (got == -1)
					errorOpen = false;
				else if (got > 0) {
					var kept = errorLimit < 0 ? got : got.min(errorLimit - error.length).max(0);
					error.addBytes(chunk, 0, kept);
					if (kept < got)
						errorCut = true;
					progressed = true;
				}
			}
			if (!(outputOpen || errorOpen))
				break;
			var left = remaining(deadline);
			if (progressed) {
				// A stream that never pauses must not outlast the deadline. What an exited child left is still read.
				if (left == 0 && (exitStatus() == null || ChildNatives.monotonicTime() >= deadline + OVERDUE_SECONDS))
					return Err(TimedOut);
				continue;
			}
			if (left == 0)
				return Err(TimedOut);
			var wanted = (outputOpen ? (Readiness.Stdout:Int) : 0) | (errorOpen ? (Readiness.Stderr:Int) : 0);
			var ready = ChildNatives.wait(held, wanted, ChildNatives.milliseconds(left));
			if (ready < 0)
				return Err(ChildNatives.lastError());
			if (ready == 0)
				return Err(TimedOut);
		}
		return Ok();
	}

	function closeInput():Void {
		var input = stdin;
		if (input != null)
			input.close();
	}

	/**
	 * Asks the child to stop: SIGTERM on POSIX (to its group when it has one of its own), which it may handle to clean
	 * up; on Windows it is ended at once, as `kill` does. Does nothing once it has exited.
	 */
	public function terminate():Void
		ChildNatives.signal(live(), false);

	/** Ends the child at once (SIGKILL, or ending it and what it started on Windows). Does nothing once it has exited. */
	public function kill():Void
		ChildNatives.signal(live(), true);

	/** Whether `close` has been called. */
	public function isClosed():Bool
		return handle == null;

	/**
	 * Releases the child: ends it if it still runs (unless it was started detached) and reaps it, and closes its pipes.
	 * The child cannot be used afterwards; closing it again does nothing.
	 */
	public function close():Void {
		var held = handle;
		handle = null;
		if (held != null)
			ChildNatives.close(held);
	}

	/** Closes the child, as `close` does. */
	public function dispose():Void
		close();

	internal function live():ChildHandle {
		var held = handle;
		if (held == null)
			throw Exception("the child process is closed");
		return held;
	}

	/** When `seconds` from now end, on the monotonic clock; -1 (never) when they are negative. */
	static function deadlineAfter(seconds:Float):Float
		return seconds < 0 ? -1.0 : ChildNatives.monotonicTime() + seconds;

	/** The seconds left before `deadline` (negative: without limit), never below 0. */
	static function remaining(deadline:Float):Float
		return deadline < 0 ? -1.0 : (deadline - ChildNatives.monotonicTime()).max(0.0);
}

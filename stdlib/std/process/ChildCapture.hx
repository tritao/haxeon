package std.process;

#if wasm
#error "std.process is not available on Wasm: a Wasm module cannot start processes"
#end
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.process.ChildNatives;
import std.thread.Semaphore;

/**
 * Captures several children at once: each one's piped output and error are read from construction on, on two threads of
 * their own, so no child stalls on a full pipe while another is being collected. For one child, `Child.capture` and
 * `Command.capture` do the same without threads; to use the bytes as they come, use `PipePump`. The time limit holds even
 * when a process the child started keeps the pipes open, and what was read is kept when it runs out. The caller closes
 * the child, after `finish`.
 */
class ChildCapture {
	final child:Child;
	final deadline:Float;
	final errorLimit:Int;
	final ended = new Semaphore();
	final output = BytesBuffer();
	final error = BytesBuffer();
	final outputPump:PipePump;
	final errorPump:PipePump;
	var streamsEnded = 0;
	var errorLength = 0;

	/** Whether standard error held more than `errorLimit` bytes; read it after `finish`. */
	public var errorTruncated(default, null) = false;

	/** Why standard output could not be read, which kills the child; read it after `finish`. */
	public var outputFailure(default, null):Null<Exception> = null;

	/** Why standard error could not be read, which kills the child; read it after `finish`. */
	public var errorFailure(default, null):Null<Exception> = null;

	/**
	 * Gives the child `timeoutSeconds` from now (negative: without limit). Of standard error at most `errorLimit` bytes are
	 * kept (negative: all of it); the rest is still read.
	 */
	public function new(child:Child, timeoutSeconds:Float = -1, errorLimit:Int = -1) {
		this.child = child;
		this.errorLimit = errorLimit;
		deadline = timeoutSeconds < 0 ? -1.0 : ChildNatives.monotonicTime() + timeoutSeconds;
		var outputStream = child.stdout, errorStream = child.stderr;
		if (outputStream == null || errorStream == null)
			throw Exception("the child's output and error are not both piped");
		outputPump = PipePump(outputStream, (chunk, count) -> output.addBytes(chunk, 0, count), failure -> {
			outputFailure = failure;
			streamEnded(failure);
		});
		errorPump = PipePump(errorStream, keepError, failure -> {
			errorFailure = failure;
			streamEnded(failure);
		});
	}

	/**
	 * Waits for both streams to end and the child to exit, and answers how it did. When the time runs out, kills the child,
	 * reads for up to `drainSeconds` more and answers `TimedOut`. Call it once.
	 */
	public function finish(drainSeconds:Float = 2.0):Result<ExitStatus, ProcessError> {
		var drained = awaitStreams(deadline);
		var result:Result<ExitStatus, ProcessError> = drained ? child.wait(remaining(deadline)) : Err(TimedOut);
		if (result.match(Err(TimedOut))) {
			try {
				child.kill();
				// Reaps it, so that it does not stay a zombie while the pipes drain.
				_ = child.wait(0.15);
			} catch (_:Exception) {}
			if (!drained)
				_ = awaitStreams(ChildNatives.monotonicTime() + drainSeconds);
		}
		outputPump.stop();
		errorPump.stop();
		return result;
	}

	/** What was read of standard output; read it after `finish`. */
	public function outputBytes():Bytes
		return output.getBytes();

	/** What was kept of standard error; read it after `finish`. */
	public function errorBytes():Bytes
		return error.getBytes();

	/** Whether both streams ended before `until` (negative: without limit). */
	function awaitStreams(until:Float):Bool {
		while (streamsEnded < 2) {
			if (until < 0)
				ended.acquire();
			else if (!ended.tryAcquire(remaining(until)))
				return false;
			streamsEnded++;
		}
		return true;
	}

	function streamEnded(failure:Null<Exception>):Void {
		if (failure != null)
			try
				child.kill()
			catch (_:Exception) {}
		ended.release();
	}

	function keepError(chunk:Bytes, count:Int):Void {
		var kept = errorLimit < 0 ? count : count.min(errorLimit - errorLength);
		if (kept > 0) {
			error.addBytes(chunk, 0, kept);
			errorLength += kept;
		}
		if (kept < count)
			errorTruncated = true;
	}

	static function remaining(until:Float):Float
		return until < 0 ? -1.0 : (until - ChildNatives.monotonicTime()).max(0.0);
}

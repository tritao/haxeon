package std.process;

#if wasm
#error "std.process is not available on Wasm: a Wasm module cannot start processes"
#end
import std.bytes.Bytes;
import std.io.IoError;
import std.io.Reader;
import std.process.ChildNatives;

/**
 * What a child writes to its standard output or error, through a pipe: its `stdout` or `stderr`, a `Reader` whose reads
 * wait as long as it takes; `readWithin` gives up after a timeout.
 */
class ChildOutput implements Reader {
	final child:Child;
	final error:Bool;

	internal function new(child:Child, error:Bool) {
		this.child = child;
		this.error = error;
	}

	function readRange(buffer:Bytes, offset:Int, length:Int):Result<Int, IoError>
		return readWithin(-1, buffer, offset, length);

	/**
	 * Reads up to `length` bytes into `buffer` from `offset` (by default to its end), waiting up to `timeoutSeconds`
	 * (negative: without limit; 0: not at all) for some to come: how many it read, which may be fewer than asked, and 0
	 * once the child has closed the stream. `TimedOut` when none came in time.
	 */
	public function readWithin(timeoutSeconds:Float, buffer:Bytes, offset:Int = 0,
			length:Int = -1):Result<Int, IoError> {
		if (timeoutSeconds.isNaN())
			throw new Exception("a timeout cannot be NaN");
		if (buffer == null)
			throw new Exception("the range is outside the buffer");
		var count = length == -1 ? buffer.length - offset : length;
		if (offset < 0 || count < 0 || offset > buffer.length - count)
			throw new Exception("the range is outside the buffer");
		if (count == 0)
			return Ok(0);
		var deadline = timeoutSeconds < 0 ? -1.0 : now() + timeoutSeconds;
		while (true) {
			var handle = child.live();
			var got = error ? ChildNatives.readStderr(handle, buffer, offset, count) : ChildNatives.readStdout(handle,
				buffer, offset, count);
			if (got > 0)
				return Ok(got);
			if (got == -1)
				return Ok(0);
			if (got == -3)
				return Err(ChildNatives.lastStreamError());
			var left = deadline < 0 ? -1.0 : deadline - now();
			if (deadline >= 0 && left <= 0)
				return Err(IoError.TimedOut);
			var ready = ChildNatives.wait(handle, error ? Readiness.Stderr : Readiness.Stdout,
				ChildNatives.milliseconds(left));
			if (ready < 0)
				return Err(ChildNatives.lastStreamError());
			if (ready == 0)
				return Err(IoError.TimedOut);
		}
	}

	static inline function now():Float
		return ChildNatives.monotonicTime();
}

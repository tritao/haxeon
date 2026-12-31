package std.process;

#if wasm
#error "std.process is not available on Wasm: a Wasm module cannot start processes"
#end
import std.bytes.Bytes;
import std.io.IoError;
import std.thread.AtomicBool;
import std.thread.Thread;

/**
 * Reads one of a child's piped streams on a thread of its own, all the time, so the child never blocks on a full pipe.
 * This is for output used while the child runs (forwarding it, parsing it line by line). To collect it at the end, use
 * `Child.capture` for one child, or `ChildCapture` for several at once.
 *
 * The stream may stay open after the child exits or is killed, held by a process it started, so the thread waits for
 * bytes only briefly at a time and `stop` ends it. The thread uses the child: `stop` or `join` it before closing that.
 */
class PipePump {
	/** How long a read waits before it looks whether `stop` was called. */
	static inline final STOP_CHECK_SECONDS = 0.05;

	final stopping = new AtomicBool(false);
	final reader:Thread<Void>;

	/**
	 * Hands each read to `receive` (the buffer is reused: copy what is kept), then calls `finished`, with what failed if a
	 * read or `receive` did. Both run on the reading thread.
	 */
	public function new(input:ChildOutput, @:escaping receive:(Bytes, Int) -> Void,
			@:escaping finished:(Null<Exception>) -> Void) {
		reader = Thread.spawn("haxeon.process.pipe", () -> {
			var failure:Null<Exception> = null;
			try
				read(input, receive)
			catch (error:Exception)
				failure = error;
			finished(failure);
		});
	}

	/** Waits for the thread, which ends with the stream. */
	public function join():Void
		reader.join();

	/** Ends the thread whether or not the stream has ended, and returns once it has. */
	public function stop():Void {
		stopping.store(true);
		reader.join();
	}

	function read(input:ChildOutput, receive:(Bytes, Int) -> Void):Void {
		var chunk = Bytes.alloc(16384);
		while (!stopping.load())
			switch input.readWithin(STOP_CHECK_SECONDS, chunk) {
				case Ok(0):
					return;
				case Ok(count):
					receive(chunk, count);
				case Err(IoError.TimedOut):
				case Err(error):
					throw Exception(error.describe());
			}
	}
}

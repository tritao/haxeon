package std.io;

import std.bytes.Bytes;

/**
 * A `Writer` that holds what it is written, `capacity` bytes, and writes it to another when it is full or flushed, so many
 * small writes cost one write of the sink. A write as long as the buffer goes straight to the sink, after what is held.
 * Disposing of it (`scoped`) flushes it; a caller that must know whether that worked calls `flush` first. Wrapping a
 * stream is the only way a stream holds anything back (ADR 0007 section 10).
 */
class BufferedWriter implements Writer implements Disposable {
	final sink:Writer;
	final buffer:Bytes;

	/** How many of `buffer`'s bytes are held. */
	var used = 0;

	/** Holds what it is written for `sink`, up to `capacity` bytes. */
	public function new(sink:Writer, capacity:Int = 16384) {
		if (capacity <= 0)
			throw new Exception("std.io.BufferedWriter: the capacity must be positive");
		this.sink = sink;
		buffer = Bytes.alloc(capacity);
	}

	function writeRange(from:Bytes, offset:Int, length:Int):Result<Void, IoError> {
		if (used + length > buffer.length) {
			try release();
			if (length >= buffer.length)
				return sink.write(from, offset, length);
		}
		buffer.blit(used, from, offset, length);
		used += length;
		return Ok();
	}

	/** Writes what it holds to the sink, and flushes the sink. */
	public function flush():Result<Void, IoError> {
		try release();
		return sink.flush();
	}

	/** Flushes, as `flush` does, without its answer. */
	public function dispose():Void
		_ = flush();

	/** Writes what it holds to the sink; a write that fails leaves it held. */
	function release():Result<Void, IoError> {
		if (used == 0)
			return Ok();
		try sink.write(buffer, 0, used);
		used = 0;
		return Ok();
	}
}

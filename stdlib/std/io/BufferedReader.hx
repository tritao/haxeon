package std.io;

import std.bytes.Bytes;
import std.bytes.BytesBuffer;

/**
 * A `Reader` that reads ahead from another, `capacity` bytes at a time, so reading a line or a byte at a time costs a read
 * of the source per buffer, not per call. It adds `readLine` and `readUntil`. A read as long as the buffer goes straight
 * to the source. Wrapping a stream is the only way a stream holds anything back (ADR 0007 section 10).
 */
class BufferedReader implements Reader {
	final source:Reader;
	final buffer:Bytes;

	/** What was read ahead and not yet taken: `buffer`'s bytes from `start` to `end`. */
	var start = 0;

	var end = 0;

	/** Reads ahead from `source`, `capacity` bytes at a time. */
	public function new(source:Reader, capacity:Int = 16384) {
		if (capacity <= 0)
			throw new Exception("a buffer's capacity must be positive");
		this.source = source;
		buffer = Bytes.alloc(capacity);
	}

	function readRange(into:Bytes, offset:Int, length:Int):Result<Int, IoError> {
		if (start == end) {
			if (length >= buffer.length)
				return source.read(into, offset, length);
			var more = try fill();
			if (!more)
				return Ok(0);
		}
		var count = end - start < length ? end - start : length;
		into.blit(offset, buffer, start, count);
		start += count;
		return Ok(count);
	}

	/** The next line, without its `"\n"` or `"\r\n"`; the rest at the end when it has no newline; null when nothing is left. */
	public function readLine():Result<Null<String>, IoError> {
		if (start == end) {
			var more = try fill();
			if (!more)
				return Ok(null);
		}
		var at = start;
		while (at < end && buffer.get(at) != "\n".code)
			at++;
		if (at < end) {
			var from = start;
			var length = at > from && buffer.get(at - 1) == "\r".code ? at - from - 1 : at - from;
			start = at + 1;
			return Ok(buffer.getString(from, length));
		}
		var line = try readUntil("\n".code);
		if (line == null)
			return Ok(null);
		var length = line.length > 0 && line.get(line.length - 1) == "\r".code ? line.length - 1 : line.length;
		return Ok(line.getString(0, length));
	}

	/**
	 * The bytes up to the next `delimiter`, without it; the rest at the end when no delimiter comes; null when nothing is
	 * left. `delimiter` is a byte, 0 to 255.
	 */
	public function readUntil(delimiter:Int):Result<Null<Bytes>, IoError> {
		if (delimiter < 0 || delimiter > 255)
			throw new Exception("the delimiter must be a byte, from 0 to 255");
		var held:Null<BytesBuffer> = null;
		while (true) {
			if (start == end) {
				var more = try fill();
				if (!more)
					return Ok(held == null ? null : held.getBytes());
			}
			var at = start;
			while (at < end && buffer.get(at) != delimiter)
				at++;
			if (at < end && held == null) {
				var found = buffer.sub(start, at - start);
				start = at + 1;
				return Ok(found);
			}
			var rest = held == null ? new BytesBuffer() : held;
			rest.addBytes(buffer, start, at - start);
			start = at < end ? at + 1 : at;
			if (at < end)
				return Ok(rest.getBytes());
			held = rest;
		}
	}

	/** Reads ahead into the empty buffer: whether the source had anything left. */
	function fill():Result<Bool, IoError> {
		start = 0;
		end = 0;
		end = try source.read(buffer, 0, buffer.length);
		return Ok(end > 0);
	}
}

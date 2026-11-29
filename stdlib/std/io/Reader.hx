package std.io;

import std.bytes.Bytes;
import std.bytes.BytesBuffer;

/**
 * A source of bytes, read a part at a time: a file (`std.fs.FileHandle`), a child's output (`ChildOutput`), the standard
 * input (`Stdio.stdin`), or another reader read ahead (`BufferedReader`). A read fails with an `IoError`, whatever the
 * source. A source writes `readRange`; `read`, `readAll` and `readText` are the interface's, which it may write better.
 */
interface Reader {
	/**
	 * Reads up to `length` bytes into `buffer` from `offset`, a range `read` has checked is inside it and is not empty: how
	 * many it read, which may be fewer than asked, and 0 at the source's end.
	 */
	private function readRange(buffer:Bytes, offset:Int, length:Int):Result<Int, IoError>;

	/**
	 * Reads up to `length` bytes into `buffer` from `offset` (by default to its end): how many it read, which may be fewer
	 * than asked, and 0 at the source's end. A range outside the buffer throws.
	 */
	function read(buffer:Bytes, offset:Int = 0, length:Int = -1):Result<Int, IoError> {
		var count = length < 0 ? buffer.length - offset : length;
		Ranges.check(buffer, offset, count, "std.io.Reader");
		return count == 0 ? Ok(0) : readRange(buffer, offset, count);
	}

	/** Reads to the source's end, and answers all of it. */
	function readAll():Result<Bytes, IoError> {
		var chunk = Bytes.alloc(16384), all = new BytesBuffer();
		while (true) {
			var got = try readRange(chunk, 0, chunk.length);
			if (got == 0)
				return Ok(all.getBytes());
			all.addBytes(chunk, 0, got);
		}
	}

	/** Reads to the source's end, and answers it as UTF-8 text. */
	function readText():Result<String, IoError> {
		var bytes = try readAll();
		return Ok(bytes.toString());
	}
}

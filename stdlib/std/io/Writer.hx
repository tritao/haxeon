package std.io;

import std.bytes.Bytes;

/**
 * A sink of bytes, written a part at a time: a file (`std.fs.FileHandle`), a child's input (`ChildInput`), the standard
 * output (`Stdio.stdout`), or another writer held back until a flush (`BufferedWriter`). A write fails with an `IoError`,
 * whatever the sink. A sink writes `writeRange`, and one that holds bytes back writes `flush`; `write` and `writeText` are
 * the interface's.
 */
interface Writer {
	/** Writes all `length` bytes of `buffer` from `offset`, a range `write` has checked is inside it and is not empty. */
	private function writeRange(buffer:Bytes, offset:Int, length:Int):Result<Void, IoError>;

	/** Writes `length` bytes of `buffer` from `offset` (by default all of it), every one of them. A range outside the buffer throws. */
	function write(buffer:Bytes, offset:Int = 0, length:Int = -1):Result<Void, IoError> {
		var count = length < 0 ? buffer.length - offset : length;
		Ranges.check(buffer, offset, count, "std.io.Writer");
		return count == 0 ? Ok() : writeRange(buffer, offset, count);
	}

	/** Writes `text` as UTF-8. */
	function writeText(text:String):Result<Void, IoError>
		return write(Bytes.ofString(text));

	/** Hands on what the sink holds back; one that holds nothing answers `Ok`. */
	function flush():Result<Void, IoError>
		return Ok();
}

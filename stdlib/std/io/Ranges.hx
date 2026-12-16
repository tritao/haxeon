package std.io;

import std.bytes.Bytes;

/** The check `read` and `write` make of the range they are given. */
internal class Ranges {
	/** Throws unless `length` bytes from `offset` are inside `buffer`: a misuse. */
	public static function check(buffer:Null<Bytes>, offset:Int,
			length:Int):Void // `offset > length - count` rather than `offset + count > length`, which overflows for a large count.
		if (buffer == null || offset < 0 || length < 0 || offset > buffer.length - length)
			throw new Exception("the range is outside the buffer");

	/** Resolves `length == -1` to the rest of `buffer` and throws unless the resulting range is inside `buffer`. */
	public static function resolve(buffer:Null<Bytes>, offset:Int, length:Int):Int {
		if (buffer == null || offset < 0 || offset > buffer.length)
			throw new Exception("the range is outside the buffer");
		var count = length == -1 ? buffer.length - offset : length;
		if (count < 0 || offset > buffer.length - count)
			throw new Exception("the range is outside the buffer");
		return count;
	}
}

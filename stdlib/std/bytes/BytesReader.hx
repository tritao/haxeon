package std.bytes;

import std.bytes.Bytes;
import std.bytes.EndOfBytes;

/**
 * Reads binary data in order from a `Bytes`, in place, from a position that each read moves past what it took. Numbers are
 * little-endian. A read of more than is left throws `EndOfBytes` and leaves the position where it was; a negative count
 * throws.
 *
 * A subclass may read from a source that arrives in pieces, such as a stream: it overrides `refill`, which is asked for more
 * when a read needs more than `remaining`.
 */
class BytesReader {
	var bytes:Bytes;
	var end:Int;
	var at = 0;

	/** The offset of the next byte. Setting it clamps it to the bytes. */
	public var position(get, set):Int;

	/** The number of bytes there are, read ones included. */
	public var length(get, never):Int;

	/** The number of bytes left to read. */
	public var remaining(get, never):Int;

	/** A reader of `bytes`, which it does not copy, from `position` on. */
	public function new(bytes:Bytes, position:Int = 0) {
		this.bytes = bytes;
		end = bytes.length;
		this.position = position;
	}

	function get_position():Int
		return at;

	function set_position(value:Int):Int
		return at = value < 0 ? 0 : value > end ? end : value;

	function get_length():Int
		return end;

	function get_remaining():Int
		return end - at;

	/** The next byte, from 0 to 255. */
	public function readUInt8():Int {
		var start = take(1);
		return bytes.get(start);
	}

	/** The next 4 bytes as an integer. */
	public function readInt32():Int {
		var start = take(4);
		return bytes.getInt32(start);
	}

	/** The next 8 bytes as an integer. */
	public function readInt64():Int64 {
		var start = take(8);
		return Int64.fromHalves(bytes.getInt32(start + 4), bytes.getInt32(start));
	}

	/** The next 8 bytes as a 64-bit IEEE float. */
	public function readFloat64():Float {
		var start = take(8);
		return bytes.getDouble(start);
	}

	/** A copy of the next `count` bytes. */
	public function readBytes(count:Int):Bytes {
		var start = take(count);
		return bytes.sub(start, count);
	}

	/** Copies the next `count` bytes into `target` from `offset`. */
	public function readInto(target:Bytes, offset:Int, count:Int):Void {
		var start = take(count);
		target.blit(offset, bytes, start, count);
	}

	/** The next `count` bytes of UTF-8 as a String. */
	public function readString(count:Int):String {
		var start = take(count);
		return bytes.getString(start, count);
	}

	/** Moves past `count` bytes, returning where they start in `bytes`. */
	function take(count:Int):Int {
		if (count < 0)
			throw Exception("a read of a negative number of bytes");
		if (count > end - at)
			refill(count);
		var start = at;
		at += count;
		return start;
	}

	/**
	 * Makes at least `count` bytes available from `at`, replacing `bytes`, `at` and `end` as it needs to, or throws. There is
	 * nothing more than the bytes given, so this throws `EndOfBytes`.
	 */
	function refill(count:Int):Void
		throw new EndOfBytes();
}

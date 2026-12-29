package compiler.core;

import std.bytes.Bytes;

/** Thrown by a `ByteReader` read past the end of its bytes. */
class EndOfBytes extends Exception {
	public function new()
		super("Eof");
}

/** The codecs' input: reads a `Bytes` in place from a position, numbers little-endian. */
class ByteReader {
	final bytes:Bytes;
	var at = 0;

	/** The read position, clamped to the bytes when set. */
	public var position(get, set):Int;

	/** The length of the bytes read. */
	public var length(get, never):Int;

	public function new(bytes:Bytes)
		this.bytes = bytes;

	function get_position():Int
		return at;

	function set_position(value:Int):Int
		return at = value < 0 ? 0 : value > bytes.length ? bytes.length : value;

	function get_length():Int
		return bytes.length;

	public function readByte():Int {
		if (at >= bytes.length)
			throw new EndOfBytes();
		return bytes.get(at++);
	}

	public function readInt32():Int {
		var start = take(4);
		return bytes.getInt32(start);
	}

	/** A 64-bit IEEE float, its low half first. */
	public function readDouble():Float {
		var low = readInt32(), high = readInt32();
		return runtime.FloatBits.fromInt64(std.Int64.make(high, low));
	}

	/** Exactly `count` bytes, copied. */
	public function read(count:Int):Bytes {
		var start = take(count);
		return bytes.sub(start, count);
	}

	/** `count` bytes of UTF-8 as a String. */
	public function readString(count:Int):String {
		var start = take(count);
		return bytes.getString(start, count);
	}

	/** Moves past `count` bytes, returning where they start. */
	function take(count:Int):Int {
		if (count < 0)
			throw Exception("A read of a negative number of bytes");
		if (count > bytes.length - at)
			throw new EndOfBytes();
		var start = at;
		at += count;
		return start;
	}
}

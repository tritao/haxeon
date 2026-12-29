package compiler.core;

import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.bytes.Encoding;

/**
 * The codecs' output: what is written collects into a `Bytes`, numbers little-endian. A subclass may override the writes to
 * consume them instead (`compiler.ir.codec.DigestOutput`).
 */
class ByteWriter {
	final buffer = new BytesBuffer();

	/** The number of bytes written so far. */
	public var length(get, never):Int;

	public function new() {}

	function get_length():Int
		return buffer.length;

	/** Writes the low 8 bits of `value`. */
	public function writeByte(value:Int):Void
		buffer.addByte(value);

	public function writeInt32(value:Int):Void
		buffer.addInt32(value);

	/** A 64-bit IEEE float, as two `writeInt32`, the low half first. */
	public function writeDouble(value:Float):Void {
		var bits = runtime.FloatBits.toInt64(value);
		writeInt32(bits.low);
		writeInt32(bits.high);
	}

	public function writeBytes(bytes:Bytes, position:Int, length:Int):Int {
		buffer.addBytes(bytes, position, length);
		return length;
	}

	/** Writes all of `bytes`. */
	public function write(bytes:Bytes):Void
		writeBytes(bytes, 0, bytes.length);

	public function writeString(value:String, encoding:Encoding = Utf8):Void
		buffer.addString(value, encoding);

	/** The bytes written, without copying them. */
	public function getBytes():Bytes
		return buffer.getBytes();
}

package std.bytes;

import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.bytes.Encoding;

/**
 * Writes binary data in order into a growing buffer, numbers little-endian: the counterpart of `BytesReader`. To patch what
 * was written, or to reuse one buffer, use `BytesBuffer`.
 *
 * Every number goes through `writeUInt8` or `writeInt32`, so a subclass that overrides those two, `writeBytes` and
 * `writeString` receives all that is written, to digest or forward it instead of keeping it.
 */
class BytesWriter {
	final buffer = new BytesBuffer();

	/** The number of bytes written so far. */
	public var length(get, never):Int;

	/** An empty writer. */
	public function new() {}

	function get_length():Int
		return buffer.length;

	/** Writes the low 8 bits of `value`. */
	public function writeUInt8(value:Int):Void
		buffer.addByte(value);

	/** Writes `value` as 4 bytes. */
	public function writeInt32(value:Int):Void
		buffer.addInt32(value);

	/** Writes `value` as 8 bytes. */
	public function writeInt64(value:Int64):Void {
		writeInt32(value.low);
		writeInt32(value.high);
	}

	/** Writes `value` as a 64-bit IEEE float, 8 bytes. */
	public function writeFloat64(value:Float):Void
		writeInt64(runtime.FloatBits.toInt64(value));

	/** Writes `length` bytes of `bytes` from `position`: by default all of those from there on. */
	public function writeBytes(bytes:Bytes, position:Int = 0, ?length:Int):Void
		buffer.addBytes(bytes, position, length ?? bytes.length - position);

	/** Writes `value` in `encoding`, without its length. */
	public function writeString(value:String, encoding:Encoding = Utf8):Void
		buffer.addString(value, encoding);

	/** The bytes written, without copying them; later writes do not change what was returned. */
	public function toBytes():Bytes
		return buffer.getBytes();
}

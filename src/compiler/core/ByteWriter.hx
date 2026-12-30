package compiler.core;

import std.bytes.Bytes;
import std.bytes.BytesWriter;

/** `std.bytes.BytesWriter` under the names the backends' codecs call. Code outside them writes with `BytesWriter`. */
class ByteWriter extends BytesWriter {
	public function writeByte(value:Int):Void
		writeUInt8(value);

	public function writeDouble(value:Float):Void
		writeFloat64(value);

	public function write(bytes:Bytes):Void
		writeBytes(bytes);

	public function getBytes():Bytes
		return toBytes();
}

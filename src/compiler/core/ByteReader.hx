package compiler.core;

import std.bytes.Bytes;
import std.bytes.BytesReader;

typedef EndOfBytes = std.bytes.EndOfBytes;

/** `std.bytes.BytesReader` under the names the backends' codecs call. Code outside them reads with `BytesReader`. */
class ByteReader extends BytesReader {
	public function readByte():Int
		return readUInt8();

	public function readDouble():Float
		return readFloat64();

	public function read(count:Int):Bytes
		return readBytes(count);
}

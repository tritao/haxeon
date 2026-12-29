package editor.debug;

import std.bytes.Bytes;

/** Little-endian values read in order from a source of bytes. Running out of them throws `EndOfInput`. */
class ByteReader {
	public function new() {}

	/** The next byte. */
	public function readByte():Int
		throw new Exception("ByteReader.readByte is not implemented");

	/** At least one and at most `count` bytes into `target` from `offset`; how many. */
	public function readBytes(target:Bytes, offset:Int, count:Int):Int
		throw new Exception("ByteReader.readBytes is not implemented");

	/** Exactly `count` bytes into `target` from `offset`. */
	public function readFullBytes(target:Bytes, offset:Int, count:Int):Void {
		while (count > 0) {
			var taken = readBytes(target, offset, count);
			offset += taken;
			count -= taken;
		}
	}

	/** The next `count` bytes. */
	public function read(count:Int):Bytes {
		var bytes = Bytes.alloc(count);
		readFullBytes(bytes, 0, count);
		return bytes;
	}

	/** The next `count` bytes as UTF-8 text. */
	public function readString(count:Int):String
		return read(count).getString(0, count);

	public function readInt32():Int {
		var first = readByte(), second = readByte(), third = readByte(), fourth = readByte();
		return first | (second << 8) | (third << 16) | (fourth << 24);
	}

	public function readDouble():Float {
		var low = readInt32(), high = readInt32();
		return runtime.FloatBits.fromInt64(std.Int64.make(high, low));
	}
}

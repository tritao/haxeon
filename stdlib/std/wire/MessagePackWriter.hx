package std.wire;

import runtime.FloatBits;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;

/**
	Small, deterministic MessagePack writer for typed codecs.

	The writer deliberately exposes format primitives instead of accepting
	Dynamic values. Generated codecs can therefore select the exact wire shape
	without reflection or intermediate object graphs.
 */
class MessagePackWriter {
	/** The largest output a writer makes by default, in bytes. */
	public static inline final DEFAULT_MAX_BYTES:Int = 16 * 1024 * 1024;

	final output:BytesBuffer;
	final maxBytes:Int;
	var size:Int;

	/** A writer refusing output over `maxBytes` bytes: a write past it throws a `MessagePackError`. */
	public function new(?maxBytes:Int = DEFAULT_MAX_BYTES) {
		if (maxBytes < 0)
			throw new Exception("MessagePack writer limit cannot be negative");
		this.output = new BytesBuffer();
		this.maxBytes = maxBytes;
		this.size = 0;
	}

	/** Writes nil. */
	public function writeNil():Void
		writeByte(0xc0);

	/** Writes `value`. */
	public function writeBool(value:Bool):Void
		writeByte(value ? 0xc3 : 0xc2);

	/** Writes a Haxe Int using MessagePack's smallest signed representation. */
	public function writeInt(value:Int):Void {
		if (value >= 0) {
			if (value <= 0x7f)
				writeByte(value);
			else if (value <= 0xff) {
				writeByte(0xcc);
				writeByte(value);
			} else if (value <= 0xffff) {
				writeByte(0xcd);
				writeUInt16(value);
			} else {
				writeByte(0xce);
				writeUInt32(value);
			}
		} else if (value >= -32) {
			writeByte(0x100 + value);
		} else if (value >= -0x80) {
			writeByte(0xd0);
			writeByte(value);
		} else if (value >= -0x8000) {
			writeByte(0xd1);
			writeUInt16(value);
		} else {
			writeByte(0xd2);
			writeUInt32(value);
		}
	}

	/** Writes a signed Haxe Int64 using the smallest MessagePack integer shape. */
	public function writeInt64(value:haxe.Int64):Void {
		var minimum = haxe.Int64.ofInt(-2147483648),
			maximum = haxe.Int64.ofInt(2147483647),
			uint32Maximum = haxe.Int64.make(0, -1);
		if (haxe.Int64.compare(value, minimum) >= 0 && haxe.Int64.compare(value, maximum) <= 0) {
			writeInt(haxe.Int64.toInt(value));
			return;
		}
		if (haxe.Int64.compare(value, maximum) > 0 && haxe.Int64.compare(value, uint32Maximum) <= 0) {
			writeByte(0xce);
			writeUInt32(haxe.Int64.toInt(value));
			return;
		}
		writeByte(0xd3);
		reserve(8);
		putUInt32(haxe.Int64.toInt(haxe.Int64.ushr(value, 32)));
		putUInt32(haxe.Int64.toInt(value));
	}

	/** Writes a MessagePack float64 value. */
	public function writeFloat(value:Float):Void {
		writeByte(0xcb);
		reserve(8);
		var bits = FloatBits.toInt64(value);
		putUInt32(haxe.Int64.toInt(haxe.Int64.ushr(bits, 32)));
		putUInt32(haxe.Int64.toInt(bits));
	}

	/** Writes `value`, as UTF-8. Throws for null: write `writeNil` instead. */
	public function writeString(value:String):Void {
		if (value == null)
			throw new Exception("MessagePack string cannot be null; writeNil instead");
		var bytes = Bytes.ofString(value);
		writeLength(bytes.length, 31, 0xa0, 0xd9, 0xda, 0xdb);
		writeBytes(bytes);
	}

	/** Compares string map keys by their encoded UTF-8 bytes. */
	public static function compareUtf8(left:String, right:String):Int {
		var leftBytes = Bytes.ofString(left),
			rightBytes = Bytes.ofString(right),
			count = leftBytes.length < rightBytes.length ? leftBytes.length : rightBytes.length;
		for (index in 0...count) {
			var leftByte = leftBytes.get(index),
				rightByte = rightBytes.get(index);
			if (leftByte < rightByte)
				return -1;
			if (leftByte > rightByte)
				return 1;
		}
		return leftBytes.length < rightBytes.length ? -1 : (leftBytes.length > rightBytes.length ? 1 : 0);
	}

	/** Writes `value` as a binary value. Throws for null. */
	public function writeBinary(value:Bytes):Void {
		if (value == null)
			throw new Exception("MessagePack binary value cannot be null; writeNil instead");
		writeLength(value.length, -1, -1, 0xc4, 0xc5, 0xc6);
		writeBytes(value);
	}

	/** Starts an array of `count` items, which the next `count` writes are. */
	public function writeArrayHeader(count:Int):Void {
		if (count < 0)
			throw new Exception("MessagePack array count cannot be negative");
		writeLength(count, 15, 0x90, -1, 0xdc, 0xdd);
	}

	/** Starts a map of `count` entries, each written as its key, then its value. */
	public function writeMapHeader(count:Int):Void {
		if (count < 0)
			throw new Exception("MessagePack map count cannot be negative");
		writeLength(count, 15, 0x80, -1, 0xde, 0xdf);
	}

	/** Writes an application-defined extension value. */
	public function writeExtension(type:Int, value:Bytes):Void {
		if (type < -128 || type > 127)
			throw new Exception("MessagePack extension type must fit in Int8");
		if (value == null)
			throw new Exception("MessagePack extension payload cannot be null");
		var length = value.length;
		switch length {
			case 1:
				writeByte(0xd4);
			case 2:
				writeByte(0xd5);
			case 4:
				writeByte(0xd6);
			case 8:
				writeByte(0xd7);
			case 16:
				writeByte(0xd8);
			default:
				if (length <= 0xff) {
					writeByte(0xc7);
					writeByte(length);
				} else if (length <= 0xffff) {
					writeByte(0xc8);
					writeUInt16(length);
				} else {
					writeByte(0xc9);
					writeUInt32(length);
				}
		}
		writeByte(type);
		writeBytes(value);
	}

	/** What was written. */
	public function getBytes():Bytes
		return output.getBytes();

	/** How many bytes were written. */
	public function byteLength():Int
		return size;

	function writeLength(length:Int, fixedLimit:Int, fixedBase:Int, smallTag:Int, mediumTag:Int, largeTag:Int):Void {
		if (length < 0)
			throw new Exception("MessagePack length cannot be negative");
		if (fixedBase >= 0 && length <= fixedLimit) {
			writeByte(fixedBase | length);
		} else if (smallTag >= 0 && length <= 0xff) {
			writeByte(smallTag);
			writeByte(length);
		} else if (mediumTag >= 0 && length <= 0xffff) {
			writeByte(mediumTag);
			writeUInt16(length);
		} else {
			writeByte(largeTag);
			writeUInt32(length);
		}
	}

	function writeBytes(value:Bytes):Void {
		reserve(value.length);
		if (value.length > 0)
			output.add(value);
	}

	function writeUInt16(value:Int):Void {
		writeByte(value >>> 8);
		writeByte(value);
	}

	function writeUInt32(value:Int):Void {
		reserve(4);
		putUInt32(value);
	}

	/** Appends `value`'s four bytes, most significant first, in room already reserved. */
	function putUInt32(value:Int):Void {
		output.addByte((value >>> 24) & 0xFF);
		output.addByte((value >>> 16) & 0xFF);
		output.addByte((value >>> 8) & 0xFF);
		output.addByte(value & 0xFF);
	}

	function writeByte(value:Int):Void {
		reserve(1);
		output.addByte(value & 0xFF);
	}

	function reserve(amount:Int):Void {
		if (amount < 0 || size > maxBytes - amount)
			throw new Exception("MessagePack output exceeds configured limit");
		size += amount;
	}
}

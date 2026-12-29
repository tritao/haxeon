package editor.debug;

import std.bytes.Bytes;

/** A `ByteReader` over bytes already in memory, from `position` on. */
class BytesReader extends ByteReader {
	/** The offset of the next byte. */
	public var position:Int;

	public final length:Int;

	final bytes:Bytes;

	public function new(bytes:Bytes, position:Int = 0) {
		super();
		this.bytes = bytes;
		this.position = position;
		length = bytes.length;
	}

	override public function readByte():Int {
		if (position >= length)
			throw new EndOfInput();
		return bytes.get(position++);
	}

	override public function readBytes(target:Bytes, offset:Int, count:Int):Int {
		if (position >= length && count > 0)
			throw new EndOfInput();
		var taken = length - position < count ? length - position : count;
		target.blit(offset, bytes, position, taken);
		position += taken;
		return taken;
	}

	override public function read(count:Int):Bytes {
		require(count);
		var taken = bytes.sub(position, count);
		position += count;
		return taken;
	}

	override public function readString(count:Int):String {
		require(count);
		var text = bytes.getString(position, count);
		position += count;
		return text;
	}

	override public function readInt32():Int {
		require(4);
		var value = bytes.getInt32(position);
		position += 4;
		return value;
	}

	function require(count:Int):Void {
		if (count < 0)
			throw new Exception("OutsideBounds");
		if (length - position < count)
			throw new EndOfInput();
	}
}

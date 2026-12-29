package editor.debug;

import std.text.StringBuilder;
import std.bytes.Bytes;

/** Little-endian memory read from the debugged process, or to be written to it. */
class Buffer {
	public final bytes:Bytes;

	public function new(size:Int)
		bytes = Bytes.alloc(size);

	public function getPointer(pos:Int, align:Align):Pointer
		return Pointer.make(getI32(pos), align.is64 ? getI32(pos + 4) : 0);

	public function setPointer(pos:Int, value:Pointer, align:Align):Void {
		setI32(pos, value.i64.low);
		if (align.is64)
			setI32(pos + 4, value.i64.high);
	}

	public inline function getI32(pos:Int):Int
		return bytes.getInt32(pos);

	public inline function getUI8(pos:Int):Int
		return bytes.get(pos);

	public inline function getUI16(pos:Int):Int
		return bytes.getUInt16(pos);

	public inline function getF32(pos:Int):Float
		return bytes.getFloat(pos);

	public inline function getF64(pos:Int):Float
		return bytes.getDouble(pos);

	public inline function setI32(pos:Int, value:Int):Void
		bytes.setInt32(pos, value);

	public inline function setF64(pos:Int, value:Float):Void
		bytes.setDouble(pos, value);

	public inline function setUI16(pos:Int, value:Int):Void
		bytes.setUInt16(pos, value);

	public inline function setUI8(pos:Int, value:Int):Void
		bytes.set(pos, value);

	/** The `length` UTF-16 units at `pos`. */
	public function readStringUCS2(pos:Int, length:Int):String {
		var text = new StringBuilder();
		for (index in 0...length)
			text.appendChar(getUI16(pos + index * 2));
		return text.toString();
	}

	/** The UTF-8 text from the start to its NUL. */
	public function readStringUTF8():String {
		var length = 0;
		while (getUI8(length) != 0)
			length++;
		return bytes.getString(0, length);
	}
}

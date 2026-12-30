package editor.debug;

import std.Int64;
import std.text.Format;

/** An address in the debugged process. */
struct Pointer implements Equatable {
	public static final NULL = new Pointer(Int64.make(0, 0));

	public final i64:Int64;

	public static function make(low:Int, high:Int):Pointer
		return new Pointer(Int64.make(high, low));

	public function offset(pos:Int):Pointer
		return new Pointer(i64 + Int64.ofInt(pos));

	/** This address minus `other`, held to the range of an Int. */
	public function sub(other:Pointer):Int {
		var difference = i64 - other.i64;
		if (difference.high != difference.low >> 31)
			return difference.high > 0 ? 0x7FFFFFFF : 0x80000000;
		return difference.low;
	}

	public function toInt():Int
		return i64.low;

	public function isNull():Bool
		return i64 == Int64.make(0, 0);

	public function isBelow(other:Pointer):Bool
		return i64 < other.i64;

	public function isAbove(other:Pointer):Bool
		return i64 > other.i64;

	public function toString():String
		return i64.high == 0
			? "0x" + Format.hex(i64.low).toUpperCase()
			: "0x" + Format.hex(i64.high).toUpperCase() + Format.hex(i64.low, 8).toUpperCase();
}

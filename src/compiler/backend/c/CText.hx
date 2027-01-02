package compiler.backend.c;

import runtime.ValueText;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;

/**
 * C text being written, as UTF-8 bytes in one buffer that is reused from file to file: a part is copied straight into it, so
 * nothing is made for a line, a function or a whole file. Each thread that lowers owns its own (`CModule.emit`). `add` and `int`
 * return the text, so the parts of a line read in order.
 */
class CText {
	static inline final FIRST_BYTES = 1 << 16;

	/** The most a text keeps when it is emptied: past it the storage is let go, so one huge file pins nothing. */
	static inline final KEPT_BYTES = 1 << 20;

	static final POWERS = [1, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000, 1000000000];

	var buffer:BytesBuffer;

	/** How many bytes the text has. */
	public var length(get, never):Int;

	inline function get_length():Int
		return buffer.length;

	public function new(initialBytes:Int = FIRST_BYTES)
		buffer = new BytesBuffer(initialBytes < 1 ? 1 : initialBytes);

	/** Appends `text`. */
	public inline function add(text:String):CText {
		buffer.addString(text);
		return this;
	}

	/** Appends the byte `code`, an ASCII character. */
	public inline function addChar(code:Int):CText {
		buffer.addByte(code);
		return this;
	}

	/** Appends `value` in decimal, without making its text. */
	public function int(value:Int):CText {
		if (value < 0) {
			// The most negative Int has no positive counterpart to take digits from.
			buffer.addString(ValueText.of(value));
			return this;
		}
		var place = 0, rest = value;
		while (place < POWERS.length - 1 && value >= POWERS[place + 1])
			place++;
		while (place >= 0) {
			var power = POWERS[place--], digit = Math.trunc(rest / power);
			buffer.addByte("0".code + digit);
			rest -= digit * power;
		}
		return this;
	}

	/** Appends `count` bytes of `bytes` from `position`. */
	public function addBytes(bytes:Bytes, position:Int, count:Int):Void
		buffer.addBytes(bytes, position, count);

	/** Appends all of `other`. */
	public function addText(other:CText):Void
		buffer.addBytes(other.storage(), 0, other.length);

	/** Forgets what was added after the first `length` bytes. */
	public function truncate(length:Int):Void
		buffer.truncate(length);

	/** Makes room for `count` more bytes at once, for a text whose size is about known. */
	public function reserve(count:Int):Void {
		buffer.ensure(count);
	}

	/** Empties the text, keeping up to `KEPT_BYTES` of storage for the next one. */
	public function clear():Void {
		if (buffer.rawBytes().length <= KEPT_BYTES)
			buffer.reset();
		else
			buffer = new BytesBuffer(FIRST_BYTES);
	}

	/** The bytes the text is in, `length` of them from the start; only to read, and only until the text changes. */
	public function storage():Bytes {
		return buffer.rawBytes();
	}

	/** A copy of the text, of its exact length. */
	public function copy():Bytes {
		var size = length;
		return storage().sub(0, size);
	}

	/** The SHA-256 of the text in hexadecimal. */
	public function digest():String
		return std.crypto.Sha256.digest(prefix(storage(), length)).toHex();

	public function toString():String
		return storage().getString(0, length);

	/** The first `count` bytes of `bytes`, in place where the runtime can. */
	public static function prefix(bytes:Bytes, count:Int):Bytes
		return if (count == bytes.length)
			bytes;
	else
		Bytes.view(bytes, 0, count);
}

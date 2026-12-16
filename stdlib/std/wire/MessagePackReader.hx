package std.wire;

import runtime.FloatBits;
import std.bytes.Bytes;
import std.text.Format;

/** A MessagePack extension value: its application-defined type and its bytes. */
typedef MessagePackExtension = {
	final type:Int;
	final value:Bytes;
}

/**
	Bounded MessagePack reader for typed codecs.

	It consumes only the primitive shapes needed by a generated codec and also
	provides skip() for forward-compatible unknown fields.
 */
class MessagePackReader {
	/** The largest input a reader takes by default, in bytes. */
	public static inline final DEFAULT_MAX_BYTES:Int = 16 * 1024 * 1024;

	/** The most items a container may have by default. */
	public static inline final DEFAULT_MAX_CONTAINER:Int = 1000000;

	/** The deepest nesting a reader takes by default. */
	public static inline final DEFAULT_MAX_DEPTH:Int = 64;

	final input:Bytes;
	var offset = 0;
	final totalBytes:Int;
	final maxContainer:Int;
	final maxDepth:Int;
	final maxBytes:Int;
	var bufferedMarker:Null<Int>;

	/** Per open container, how many values are left in it; a map's entry is two, its key and its value. */
	final remaining:Array<Int> = [];

	/**
	 * A reader of `bytes`, refusing more than `maxContainer` items in a container, `maxDepth` levels of nesting, or
	 * input over `maxBytes` bytes. Each read throws a `MessagePackError` when the input is malformed or past a limit.
	 */
	public function new(bytes:Bytes, ?maxContainer:Int = DEFAULT_MAX_CONTAINER, ?maxDepth:Int = DEFAULT_MAX_DEPTH,
			?maxBytes:Int = DEFAULT_MAX_BYTES) {
		if (bytes == null)
			throw new Exception("MessagePack input cannot be null");
		if (maxContainer < 0 || maxDepth < 0 || maxBytes < 0)
			throw new Exception("MessagePack reader limits cannot be negative");
		this.input = bytes;
		this.totalBytes = bytes.length;
		this.maxContainer = maxContainer;
		this.maxDepth = maxDepth;
		this.maxBytes = maxBytes;
		this.bufferedMarker = null;
		if (totalBytes > maxBytes)
			throw new WireFailure(LimitExceeded("MessagePack input exceeds configured limit"));
	}

	/** How many bytes have been read. */
	public function position():Int
		return offset - (bufferedMarker == null ? 0 : 1);

	/** Whether every byte has been read, and every container left. */
	public function atEnd():Bool
		return bufferedMarker == null && offset == totalBytes && remaining.length == 0;

	/** Fails the decode with `TrailingData` unless the input is consumed: a decoded value must be the whole input. */
	public function requireEnd():Void {
		if (!atEnd())
			throw new WireFailure(TrailingData);
	}

	/** Returns whether the next value is nil without consuming it. */
	public function isNil():Bool
		return peekMarker() == 0xc0;

	/** Returns whether the next value is a string without consuming it. */
	public function isString():Bool {
		var marker = peekMarker();
		return (marker >= 0xa0 && marker <= 0xbf) || marker == 0xd9 || marker == 0xda || marker == 0xdb;
	}

	function peekMarker():Int {
		if (bufferedMarker == null && offset < totalBytes)
			bufferedMarker = readUInt8();
		return bufferedMarker ?? -1;
	}

	/** Reads nil. Throws when what comes next is not. */
	public function readNil():Void {
		beginValue();
		expect(0xc0, "nil");
	}

	/** Reads a boolean. Throws when what comes next is not one. */
	public function readBool():Bool {
		beginValue();
		var marker = readByte();
		if (marker == 0xc2)
			return false;
		if (marker == 0xc3)
			return true;
		unexpected(marker, "boolean");
	}

	/** Reads an integer that fits in an `Int`. Throws when what comes next is not one, or does not fit. */
	public function readInt():Int {
		beginValue();
		var marker = readByte();
		if (marker <= 0x7f)
			return marker;
		if (marker >= 0xe0)
			return marker - 0x100;
		switch marker {
			case 0xcc:
				return readUInt8();
			case 0xcd:
				return readUInt16();
			case 0xce:
				var value = readInt32();
				if (value < 0)
					throw new WireFailure(Malformed("MessagePack uint32 does not fit in Haxe Int"));
				return value;
			case 0xd0:
				return signedByte(readByte());
			case 0xd1:
				return signed16(readUInt16());
			case 0xd2:
				return readInt32();
			case 0xcf, 0xd3:
				throw new WireFailure(Malformed("MessagePack Int64 requires readInt64"));
			default:
				unexpected(marker, "integer");
		}
	}

	/** Reads signed MessagePack integers into an Int64. */
	public function readInt64():Int64 {
		beginValue();
		var marker = readByte();
		if (marker <= 0x7f)
			return marker;
		if (marker >= 0xe0)
			return marker - 0x100;
		switch marker {
			case 0xcc:
				return readUInt8();
			case 0xcd:
				return readUInt16();
			case 0xce:
				return Int64.fromHalves(0, readInt32());
			case 0xcf:
				var high = readInt32();
				if (high < 0)
					throw new WireFailure(Malformed("MessagePack uint64 does not fit in signed Int64"));
				return Int64.fromHalves(high, readInt32());
			case 0xd0:
				return signedByte(readByte());
			case 0xd1:
				return signed16(readUInt16());
			case 0xd2:
				return readInt32();
			case 0xd3:
				var high = readInt32();
				return Int64.fromHalves(high, readInt32());
			default:
				unexpected(marker, "integer");
		}
	}

	/** Reads a float, 32- or 64-bit. Throws when what comes next is not one. */
	public function readFloat():Float {
		beginValue();
		var marker = readByte();
		if (marker == 0xca)
			return decodeFloat32(readInt32());
		if (marker == 0xcb) {
			var high = readInt32();
			return FloatBits.fromInt64(Int64.fromHalves(high, readInt32()));
		}
		throw new WireFailure(Malformed('Expected MessagePack float, got marker 0x${Format.hex(marker, 2)}'));
	}

	/** Decode IEEE-754 binary32 without adding a target-specific byte ABI. */
	function decodeFloat32(bits:Int):Float {
		var sign = (bits >>> 31) == 0 ? 1.0 : -1.0,
			exponent = (bits >>> 23) & 0xff,
			fraction = bits & 0x7fffff;
		if (exponent == 0xff)
			return fraction == 0 ? sign * (1.0 / 0.0) : 0.0 / 0.0;
		if (exponent == 0)
			return sign * (fraction / 8388608.0) * 2.0.pow(-126.0);
		return sign * (1.0 + fraction / 8388608.0) * 2.0.pow(exponent - 127.0);
	}

	/** Reads a string, from its UTF-8. Throws when what comes next is not one. */
	public function readString():String {
		beginValue();
		var length = readLength(readByte(), 31, 0xa0, 0xd9, 0xda, 0xdb, "string");
		return readStringBytes(length);
	}

	/** Reads a binary value. Throws when what comes next is not one. */
	public function readBinary():Bytes {
		beginValue();
		var length = readLength(readByte(), -1, -1, 0xc4, 0xc5, 0xc6, "binary");
		return readBytes(length);
	}

	/**
	 * Enters the array that comes next and returns how many items follow, which are read while `hasItem()` answers true.
	 * Throws when what comes next is not an array.
	 */
	public function readArrayHeader():Int {
		beginValue();
		return enter(readLength(readByte(), 15, 0x90, -1, 0xdc, 0xdd, "array"), 1);
	}

	/**
	 * Enters the map that comes next and returns how many entries follow; while `hasItem()` answers true, an entry
	 * follows, read as its key, then its value. Throws when what comes next is not a map.
	 */
	public function readMapHeader():Int {
		beginValue();
		return enter(readLength(readByte(), 15, 0x80, -1, 0xde, 0xdf, "map"), 2);
	}

	function enter(count:Int, valuesPerItem:Int):Int {
		if (remaining.length >= maxDepth)
			throw new WireFailure(LimitExceeded("MessagePack nesting exceeds configured limit"));
		if (valuesPerItem > 1 && count > 0x3fffffff)
			throw new WireFailure(LimitExceeded("MessagePack map is too large"));
		remaining.push(count * valuesPerItem);
		return count;
	}

	/**
	 * Whether the container entered last has another item; answering false, it leaves the container. Every container is
	 * read this way to its end, so one with more items than its reader took fails the decode, and reading past its end
	 * does too, rather than reading on into the values after it.
	 */
	public function hasItem():Bool {
		if (remaining.length == 0)
			throw new Exception("no container is open");
		if (remaining[remaining.length - 1] > 0)
			return true;
		remaining.pop();
		return false;
	}

	/** Counts the value about to be read against the container it is in. */
	function beginValue():Void {
		var top = remaining.length - 1;
		if (top < 0)
			return;
		if (remaining[top] == 0)
			throw new WireFailure(Malformed("MessagePack container has ended"));
		remaining[top]--;
	}

	/** Reads an extension value. Throws when what comes next is not one. */
	public function readExtension():MessagePackExtension {
		beginValue();
		var marker = readByte(), length:Int;
		switch marker {
			case 0xd4:
				length = 1;
			case 0xd5:
				length = 2;
			case 0xd6:
				length = 4;
			case 0xd7:
				length = 8;
			case 0xd8:
				length = 16;
			case 0xc7:
				length = checkedLength(readUInt8(), "extension");
			case 0xc8:
				length = checkedLength(readUInt16(), "extension");
			case 0xc9:
				length = readLength32("extension");
			default:
				unexpected(marker, "extension");
		}
		var type = signedByte(readByte());
		return {type: type, value: readBytes(length)};
	}

	/** Skips one complete value, including nested arrays, maps, or extensions. */
	public function skip():Void {
		beginValue();
		skipValue(remaining.length);
	}

	function skipValue(depth:Int):Void {
		if (depth > maxDepth)
			throw new WireFailure(LimitExceeded("MessagePack nesting exceeds configured limit"));
		var marker = readByte();
		if (marker <= 0x7f || marker >= 0xe0 || marker == 0xc0 || marker == 0xc2 || marker == 0xc3)
			return;
		if (marker >= 0xa0 && marker <= 0xbf) {
			skipBytes(marker - 0xa0);
			return;
		}
		if (marker >= 0x90 && marker <= 0x9f) {
			skipItems(marker - 0x90, depth + 1, false);
			return;
		}
		if (marker >= 0x80 && marker <= 0x8f) {
			skipItems(marker - 0x80, depth + 1, true);
			return;
		}
		switch marker {
			case 0xcc:
				skipBytes(1);
			case 0xcd:
				skipBytes(2);
			case 0xce, 0xd2:
				skipBytes(4);
			case 0xcf, 0xd3, 0xcb:
				skipBytes(8);
			case 0xca:
				skipBytes(4);
			case 0xd0:
				skipBytes(1);
			case 0xd1:
				skipBytes(2);
			case 0xd9:
				skipBytes(readUInt8());
			case 0xda:
				skipBytes(readUInt16());
			case 0xdb:
				skipBytes(readLength32("string"));
			case 0xc4:
				skipBytes(readUInt8());
			case 0xc5:
				skipBytes(readUInt16());
			case 0xc6:
				skipBytes(readLength32("binary"));
			case 0xdc:
				skipItems(readUInt16(), depth + 1, false);
			case 0xdd:
				skipItems(readLength32("array"), depth + 1, false);
			case 0xde:
				skipItems(readUInt16(), depth + 1, true);
			case 0xdf:
				skipItems(readLength32("map"), depth + 1, true);
			case 0xd4:
				skipBytes(2);
			case 0xd5:
				skipBytes(3);
			case 0xd6:
				skipBytes(5);
			case 0xd7:
				skipBytes(9);
			case 0xd8:
				skipBytes(17);
			case 0xc7:
				skipBytes(readUInt8() + 1);
			case 0xc8:
				skipBytes(readUInt16() + 1);
			case 0xc9:
				skipBytes(readLength32("extension") + 1);
			default:
				throw new WireFailure(Malformed('Unsupported MessagePack marker 0x${Format.hex(marker, 2)}'));
		}
	}

	function skipItems(count:Int, depth:Int, map:Bool):Void {
		checkContainer(count);
		if (map && count > 0x3fffffff)
			throw new WireFailure(LimitExceeded("MessagePack map is too large"));
		var total = map ? count * 2 : count;
		for (_ in 0...total)
			skipValue(depth);
	}

	function readLength(marker:Int, fixedLimit:Int, fixedBase:Int, smallTag:Int, mediumTag:Int, largeTag:Int,
			kind:String):Int {
		if (fixedBase >= 0 && marker >= fixedBase && marker <= fixedBase + fixedLimit)
			return checkedLength(marker - fixedBase, kind);
		if (marker == smallTag)
			return checkedLength(readUInt8(), kind);
		if (marker == mediumTag)
			return checkedLength(readUInt16(), kind);
		if (marker == largeTag)
			return readLength32(kind);
		unexpected(marker, kind);
	}

	function readLength32(kind:String):Int {
		var value = readInt32();
		if (value < 0)
			throw new WireFailure(Malformed('MessagePack $kind length does not fit in Haxe Int'));
		return checkedLength(value, kind);
	}

	function checkedLength(value:Int, kind:String):Int {
		if (value < 0)
			throw new WireFailure(Malformed('Invalid MessagePack $kind length'));
		if ((kind == "array" || kind == "map") && value > maxContainer)
			throw new WireFailure(LimitExceeded('MessagePack $kind exceeds configured limit'));
		if (value > maxBytes || value > totalBytes - offset
			|| (kind == "map" && (value > 0x3fffffff || value * 2 > totalBytes - offset)))
			throw new WireFailure(Malformed('Invalid MessagePack $kind length'));
		return value;
	}

	function readStringBytes(length:Int):String {
		if (length == 0)
			return "";
		return take(length).getString(offset - length, length);
	}

	function readBytes(length:Int):Bytes
		return take(length).sub(offset - length, length);

	function skipBytes(length:Int):Void {
		if (length < 0)
			throw new WireFailure(Truncated);
		take(length);
	}

	function readUInt8():Int
		return take(1).get(offset - 1);

	function readUInt16():Int {
		var bytes = take(2);
		return (bytes.get(offset - 2) << 8) | bytes.get(offset - 1);
	}

	function readInt32():Int {
		var bytes = take(4);
		return (bytes.get(offset - 4) << 24) | (bytes.get(offset - 3) << 16) | (bytes.get(offset - 2) << 8)
			| bytes.get(offset - 1);
	}

	/** Moves past the next `count` bytes and answers the input, or fails the decode with `Truncated` when it ends first. */
	inline function take(count:Int):Bytes {
		if (count > totalBytes - offset)
			throw new WireFailure(Truncated);
		offset += count;
		return input;
	}

	function signedByte(value:Int):Int
		return value >= 0x80 ? value - 0x100 : value;

	function signed16(value:Int):Int
		return value >= 0x8000 ? value - 0x10000 : value;

	function checkContainer(count:Int):Void
		if (count < 0 || count > maxContainer)
			throw new WireFailure(LimitExceeded("MessagePack container exceeds configured limit"));

	function readByte():Int {
		if (bufferedMarker != null) {
			var marker = bufferedMarker;
			bufferedMarker = null;
			return cast marker;
		}
		return readUInt8();
	}

	function expect(expected:Int, kind:String):Void {
		var marker = readByte();
		if (marker != expected)
			unexpected(marker, kind);
	}

	@:noReturn
	static function unexpected(marker:Int, expected:String):Void
		throw new WireFailure(Malformed('Expected MessagePack $expected, got marker 0x${Format.hex(marker, 2)}'));
}

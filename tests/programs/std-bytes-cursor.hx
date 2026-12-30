import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;
import std.bytes.EndOfBytes;

/** Whether `action` throws `EndOfBytes`. */
function ends(action:() -> Void):Bool {
	try {
		action();
	} catch (_:EndOfBytes) {
		return true;
	}
	return false;
}

/** A reader whose bytes arrive one at a time from `source`. */
class Trickle extends BytesReader {
	final source:Bytes;

	public function new(source:Bytes) {
		super(Bytes.alloc(source.length));
		this.source = source;
		end = 0;
	}

	override function refill(count:Int):Void {
		if (at + count > source.length)
			throw new EndOfBytes();
		while (end < at + count) {
			bytes.set(end, source.get(end));
			end++;
		}
	}
}

function main():Int {
	var output = new BytesWriter();
	output.writeUInt8(0x1ff);
	output.writeInt32(-2);
	output.writeInt64(std.Int64.make(1, -1));
	output.writeFloat64(-1.5);
	output.writeString("né");
	output.writeBytes(Bytes.ofString("abcd"), 1);
	output.writeBytes(Bytes.ofString("abcd"), 1, 2);
	if (output.length != 29)
		return 1;
	var bytes = output.toBytes();
	output.writeUInt8(0);
	if (bytes.length != 29 || output.length != 30)
		return 2;
	var input = new BytesReader(bytes);
	if (input.readUInt8() != 0xff || input.readInt32() != -2)
		return 3;
	var wide = input.readInt64();
	if (wide.high != 1 || wide.low != -1 || input.readFloat64() != -1.5)
		return 4;
	if (input.readString(3) != "né" || input.readBytes(3).toString() != "bcd")
		return 5;
	var target = Bytes.alloc(2);
	input.readInto(target, 0, 2);
	if (target.toString() != "bc" || input.remaining != 0 || input.position != input.length)
		return 6;
	if (!ends(() -> input.readUInt8()))
		return 7;
	input.position = 27;
	if (!ends(() -> input.readInt32()) || input.position != 27)
		return 8;
	input.position = -5;
	if (input.position != 0)
		return 9;
	input.position = 100;
	if (input.position != 29)
		return 10;
	var slow = new Trickle(bytes);
	if (slow.readUInt8() != 0xff || slow.readInt32() != -2 || slow.readInt64() != wide)
		return 11;
	if (!ends(() -> slow.readBytes(100)))
		return 12;
	return 42;
}

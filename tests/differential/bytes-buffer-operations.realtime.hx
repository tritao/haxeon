// BytesBuffer encoding, dynamic growth past initial capacity, subrange addBytes and bounds checks.
import std.Int64;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;

class Main {
	static function rejects(action:() -> Void):String {
		try {
			action();
			return "accepted";
		} catch (_:Dynamic) {
			return "rejected";
		}
	}

	static function main():Void {
		var buf = new BytesBuffer();
		println(buf.length);
		buf.addByte(0x1AB);
		buf.addInt32(0x12345678);
		buf.addInt32(-1);
		buf.addInt64(Int64.make(0x01020304, 0x05060708));
		buf.addFloat(1.5);
		buf.addDouble(-2.25);
		buf.addString("café€");

		var src = Bytes.ofHex("0a0b0c0d0e0f");
		buf.add(src);
		buf.addBytes(src, 2, 3);
		buf.addBytes(src, 6, 0);
		println(rejects(() -> buf.addBytes(src, -1, 1)));
		println(rejects(() -> buf.addBytes(src, 4, 3)));
		println(rejects(() -> buf.addBytes(src, 0, -1)));

		// Trigger growth past initial 64-byte capacity.
		for (i in 0...80)
			buf.addByte(i);

		println(buf.length);
		var out = buf.getBytes();
		println(out.length);
		println(out.get(0));
		println(out.getInt32(1) + " " + out.getInt32(5));
		var i64 = out.getInt64(9);
		println(i64.high + " " + i64.low);
		println(out.getFloat(17) + " " + out.getDouble(21));
		println(out.getString(29, 8));
		println(out.sub(37, 9).toHex());
		println(out.get(46) + " " + out.get(125));
	}
}

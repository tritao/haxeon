// Bytes.fill and the 16-bit and Int64 accessors as Haxe's HashLink Bytes has them: a range outside the bytes throws before
// anything is written, and a fill stores each value's low byte. What a write throws differs (haxe.io.Error.OutsideBounds in
// Haxe). A read outside the bytes reads 0 in Haxe and throws in Haxeon, so it is not compared here (stdlib/UPSTREAM.md;
// tests/programs/bytes-access.hx).
import runtime.ValueText;
import std.bytes.Bytes;

class Main {
	static function dump(bytes:Bytes):String
		return [for (index in 0...bytes.length) ValueText.of(bytes.get(index))].join(",");

	static function rejects(action:() -> Void):String {
		try {
			action();
			return "accepted";
		} catch (error:Dynamic) {
			return "rejected";
		}
	}

	static function main() {
		var bytes = Bytes.alloc(10);
		bytes.fill(0, 10, 7);
		println(dump(bytes));
		bytes.fill(2, 3, 0x1FF);
		println(dump(bytes));
		bytes.fill(10, 0, 1);
		bytes.fill(0, 0, 1);
		println(dump(bytes));
		println(rejects(() -> bytes.fill(-1, 2, 1)));
		println(rejects(() -> bytes.fill(0, -1, 1)));
		println(rejects(() -> bytes.fill(8, 3, 1)));
		println(rejects(() -> bytes.fill(11, 0, 1)));
		println(rejects(() -> bytes.fill(1, 0x7FFFFFFF, 1)));
		println(dump(bytes));

		bytes.setUInt16(0, 0x12345);
		println(bytes.getUInt16(0) + " " + bytes.get(0) + " " + bytes.get(1));
		bytes.setUInt16(8, 0xFFFF);
		println(bytes.getUInt16(8));
		println(rejects(() -> bytes.setUInt16(9, 1)));

		bytes.setInt64(1, std.Int64.make(0x01020304, 0x05060708));
		var read = bytes.getInt64(1);
		println(read.high + " " + read.low + " " + dump(bytes));
		println(rejects(() -> bytes.setInt64(3, std.Int64.ofInt(1))));
		bytes.setInt64(2, std.Int64.ofInt(-1));
		println(dump(bytes));
	}
}

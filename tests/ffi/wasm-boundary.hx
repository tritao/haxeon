// The bytes that cross between a Wasm guest and linear memory: struct copies both ways, C strings read from it and text
// written for the host. tests/runtime/wasm-boundary-host.js lays the inputs out in the host's region and checks the
// outputs; the `bench` functions repeat one kind of crossing for it to time.
import std.bytes.Bytes;

@:hlNative("haxeon_runtime", "structFromLinear")
extern function fromLinear(pointer:Int, size:Int):Bytes;

@:hlNative("haxeon_runtime", "structToLinear")
extern function toLinear(bytes:Bytes, pointer:Int, size:Int):Void;

@:hlNative("haxeon_runtime", "structGetUtf8")
extern function readUtf8(record:Bytes, offset:Int, nullable:Bool):Null<String>;

class Layout {
	/** `count`, then `count` string addresses, then their `count` byte lengths. */
	public static inline final TABLE = 65536;

	/** One UTF-16 length per string, as the guest counted it. */
	public static inline final UNITS = 98304;

	public static inline final INPUT = 131072;
	public static inline final OUTPUT = 524288;
}

/** Copies `size` bytes in, then the whole and all but its first byte back out, from `output`. */
function roundTrip(size:Int, output:Int):Int {
	var bytes = fromLinear(Layout.INPUT + (size & 3), size);
	if (bytes.length != size)
		return -1;
	toLinear(bytes, output, size);
	output += size;
	if (size > 0) {
		toLinear(Bytes.view(bytes, 1, size - 1), output, size - 1);
		output += size - 1;
	}
	return output;
}

function main():Int {
	var output = Layout.OUTPUT;
	var size = 0;
	while (size <= 40) {
		output = roundTrip(size, output);
		if (output < 0)
			return 1;
		size++;
	}
	output = roundTrip(70001, output);
	if (output < 0)
		return 2;
	var count = fromLinear(Layout.TABLE, 4).getInt32(0);
	var table = fromLinear(Layout.TABLE, 4 + 8 * count);
	var units = Bytes.alloc(8 * count);
	for (index in 0...count) {
		var text = readUtf8(table, 4 + 4 * index, false) ?? "?";
		println(text);
		units.setInt32(8 * index, text.byteLength());
		// The same text made from bytes, which finds its length on its own.
		var bytes = fromLinear(table.getInt32(4 + 4 * index), table.getInt32(4 + 4 * (count + index)));
		units.setInt32(8 * index + 4, bytes.toString().byteLength());
	}
	toLinear(units, Layout.UNITS, units.length);
	return 42;
}

function benchBytes(rounds:Int):Int {
	for (round in 0...rounds)
		toLinear(fromLinear(Layout.INPUT, 65536), Layout.OUTPUT, 65536);
	return rounds;
}

/** Reads the last string of the table. */
function benchText(rounds:Int):Int {
	var count = fromLinear(Layout.TABLE, 4).getInt32(0);
	var table = fromLinear(Layout.TABLE, 4 + 4 * count);
	var total = 0;
	for (round in 0...rounds)
		total += (readUtf8(table, 4 * count, false) ?? "").byteLength();
	return total;
}

function benchPrint(rounds:Int):Int {
	var count = fromLinear(Layout.TABLE, 4).getInt32(0);
	var table = fromLinear(Layout.TABLE, 4 + 4 * count);
	var text = readUtf8(table, 4 * count, false) ?? "";
	for (round in 0...rounds)
		println(text);
	return rounds;
}

package std.bytes;

import std.bytes.BytesBounds.outsideBounds;
import std.bytes.BytesView;

/**
 * Bytes methods written in Haxe once for every target: `fill`, the 16-bit and the Int64 accessors. A read or a write
 * outside the bytes throws, as every Bytes method's does.
 * The compiler maps each method to its function here (`PlatformAbi`) and loads this module only where a program calls one, as it
 * does `BytesHex`.
 */
@:noGc function fill(bytes:Bytes, pos:Int, len:Int, value:Int):Void {
	// `len > length - pos` rather than `pos + len > length`, which overflows for a large len.
	if (pos < 0 || len < 0 || len > bytes.length - pos)
		outsideBounds();
	for (index in pos...pos + len)
		bytes.set(index, value);
}

@:noGc internal function getUInt16(bytes:Bytes, pos:Int):Int {
	if (pos < 0 || pos > bytes.length - 2)
		outsideBounds();
	return bytes.get(pos) | (bytes.get(pos + 1) << 8);
}

@:noGc internal function setUInt16(bytes:Bytes, pos:Int, value:Int):Void {
	if (pos < 0 || pos > bytes.length - 2)
		outsideBounds();
	bytes.set(pos, value);
	bytes.set(pos + 1, value >> 8);
}

@:noGc internal function getInt64(bytes:Bytes, pos:Int):Int64 {
	if (pos < 0 || pos > bytes.length - 8)
		outsideBounds();
	return Int64.fromHalves(bytes.getInt32(pos + 4), bytes.getInt32(pos));
}

@:noGc internal function setInt64(bytes:Bytes, pos:Int, value:Int64):Void {
	if (pos < 0 || pos > bytes.length - 8)
		outsideBounds();
	bytes.setInt32(pos + 4, value.high);
	bytes.setInt32(pos, value.low);
}

/**
 * The `length` bytes from `offset`, the whole by default, to read in place: a borrowed view, which copies nothing and cannot be
 * kept. `BytesView.of` is the form a `@:noGc` function can call.
 */
function view(bytes:Bytes, offset:Int = 0, ?length:Int):BytesView
	return BytesView.of(bytes, offset, length ?? bytes.length - offset);

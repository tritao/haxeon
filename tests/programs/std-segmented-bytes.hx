// std.bytes.SegmentedBytes: chunked zero-reallocation byte builder on every target.
import std.bytes.Bytes;
import std.bytes.SegmentedBytes;

function throws(action:() -> Void):Bool {
	try {
		action();
		return false;
	} catch (_:Exception) {
		return true;
	}
}

function main():Int {
	// Empty builder.
	var empty = new SegmentedBytes();
	if (empty.length != 0 || empty.segmentCount != 0 || empty.toBytes().length != 0)
		return 1;

	// Small chunk size to exercise chunk boundaries and straddling writes.
	var builder = new SegmentedBytes(6);
	builder.addByte(0x1AB); // offset 1
	builder.addInt32(0x04030201); // offset 5 (fits in first chunk)
	builder.addInt32(0x08070605); // straddles chunk 0 (1 byte) and chunk 1 (3 bytes)
	if (builder.length != 9 || builder.segmentCount != 2)
		return 2;

	var snapshot = builder.toBytes();
	if (snapshot.length != 9 || snapshot.toHex() != "ab0102030405060708")
		return 3;

	// addBytes with whole Bytes, slice, empty slice, and payload larger than chunkSize.
	var piece = Bytes.ofString("0123456789abcdef");
	builder.addBytes(piece, 2, 0);
	if (builder.length != 9)
		return 4;
	builder.addBytes(piece, 2, 4); // "2345" -> crosses into chunk 2
	builder.addBytes(piece); // 16 bytes (> chunkSize 6)
	if (builder.length != 29)
		return 5;

	var full = builder.toBytes();
	if (full.length != 29)
		return 6;
	if (full.sub(0, 9).toHex() != "ab0102030405060708")
		return 7;
	if (full.getString(9, 4) != "2345")
		return 8;
	if (full.getString(13, 16) != "0123456789abcdef")
		return 9;

	// Previously returned snapshot is independent of subsequent writes and clear().
	builder.clear();
	if (builder.length != 0 || builder.segmentCount != 0 || builder.toBytes().length != 0)
		return 10;
	builder.addInt32(-2);
	if (builder.length != 4 || builder.segmentCount != 1 || builder.toBytes().toHex() != "feffffff")
		return 11;
	if (snapshot.toHex() != "ab0102030405060708")
		return 12;

	// Many chunks to verify sequential integrity across dozens of segments.
	var many = new SegmentedBytes(17);
	for (i in 0...500)
		many.addByte(i & 0xFF);
	var joined = many.toBytes();
	if (joined.length != 500)
		return 13;
	for (i in 0...500)
		if (joined.get(i) != (i & 0xFF))
			return 14;

	// Misuse errors throw Exception.
	if (!throws(() -> new SegmentedBytes(0)) || !throws(() -> new SegmentedBytes(-4)))
		return 15;
	if (!throws(() -> builder.addBytes(piece, -1, 2))
		|| !throws(() -> builder.addBytes(piece, 0, -1))
		|| !throws(() -> builder.addBytes(piece, 10, 10)))
		return 16;

	return 42;
}

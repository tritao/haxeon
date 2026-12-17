// std.bytes.BytesBuffer extensions on every target: initialCapacity, addUInt16, reset keeping unshared storage,
// ensure/reserve, rawBytes zero-copy access, copy-on-write getBytes, and misuse errors.
import std.bytes.Bytes;
import std.bytes.BytesBuffer;

function throws(action:() -> Void):Bool {
	try {
		action();
		return false;
	} catch (_:Exception) {
		return true;
	}
}

function main():Int {
	var buffer = new BytesBuffer(4);
	if (buffer.length != 0 || buffer.rawBytes().length != 4)
		return 1;
	buffer.addByte(0x1AB);
	buffer.addUInt16(0x12345);
	buffer.addInt32(0x01020304);
	if (buffer.length != 7 || buffer.rawBytes().length < 7)
		return 2;
	buffer.addInt32(-2);
	var snapshot = buffer.getBytes();
	if (snapshot.length != 11 || snapshot.toHex() != "ab452304030201feffffff")
		return 3;

	// Copy-on-write after getBytes: reset + write allocates fresh storage so snapshot stays untouched.
	buffer.reset();
	buffer.addByte(0x11);
	if (snapshot.get(0) != 0xAB || buffer.rawBytes().get(0) != 0x11)
		return 4;

	// reset on an unshared buffer reuses the same backing storage until growth.
	var reusable = new BytesBuffer(8);
	var storage = reusable.rawBytes();
	reusable.addInt32(42);
	reusable.reset();
	for (index in 0...8)
		reusable.addByte(index);
	if (reusable.rawBytes() != storage || reusable.length != 8)
		return 5;
	reusable.addByte(0xFF);
	if (reusable.rawBytes() == storage || reusable.length != 9)
		return 6;

	// ensure makes room without writing; reserve hands out an offset to patch later.
	var framed = new BytesBuffer(2);
	framed.ensure(64);
	var roomy = framed.rawBytes();
	if (framed.length != 0 || roomy.length < 64)
		return 7;
	var prefix = framed.reserve(4);
	framed.add(Bytes.ofString("hello"));
	framed.rawBytes().setInt32(prefix, framed.length - 4);
	if (prefix != 0 || framed.length != 9 || framed.rawBytes() != roomy
		|| framed.getBytes().toHex() != "0500000068656c6c6f")
		return 8;
	if (framed.reserve(0) != 9 || framed.reserve(3) != 9 || framed.length != 12)
		return 9;
	framed.ensure(0);

	// Misuses throw.
	if (!throws(() -> new BytesBuffer(0)) || !throws(() -> new BytesBuffer(-8)))
		return 10;
	if (!throws(() -> framed.ensure(-1)) || !throws(() -> _ = framed.reserve(-1)) || framed.length != 12)
		return 11;
	if (!throws(() -> framed.ensure(0x7FFFFFFF)))
		return 12;
	return 42;
}

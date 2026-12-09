import std.random.SecureRandom;

// std.random.SecureRandom: the system's secure bytes, as many as asked, different on each call.

function main():Int {
	var first = SecureRandom.bytes(32), second = SecureRandom.bytes(32);
	if (first.length != 32 || second.length != 32)
		return 1;
	if (first.compare(second) == 0)
		return 2;
	if (SecureRandom.bytes(0).length != 0)
		return 3;
	var large = SecureRandom.bytes(1 << 16), zeros = 0;
	for (index in 0...large.length)
		if (large.get(index) == 0)
			zeros++;
	// About 256 of 65536 bytes are zero; a source that wrote nothing would leave them all.
	if (zeros > 1024)
		return 4;
	return 42;
}

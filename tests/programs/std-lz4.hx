// std.compression.Lz4: raw & framed LZ4 compression/decompression, levels, edge cases, and error variants.
import std.bytes.Bytes;
import std.compression.CompressionError;
import std.compression.Lz4;

function isErr<T>(result:Result<T, CompressionError>):Bool
	return switch result {
		case Ok(_): false;
		case Err(_): true;
	}

function main():Int {
	// maxCompressedSize sanity.
	if (Lz4.maxCompressedSize(-1) != 0 || Lz4.maxCompressedSize(0) != 16 || Lz4.maxCompressedSize(1024) <= 1024)
		return 1;

	// Empty input round-trip.
	var empty = Bytes.alloc(0);
	var emptyDecoded = Lz4.decompress(empty, 0);
	switch emptyDecoded {
		case Ok(bytes):
			if (bytes.length != 0)
				return 2;
		case Err(_):
			return 3;
	}

	// Empty compress & framed round-trip.
	var emptyCompressed = switch Lz4.compress(empty) {
		case Ok(b): b;
		case Err(_): return 10;
	};
	if (emptyCompressed.length != 0)
		return 11;

	var emptyFramed = switch Lz4.compressFramed(empty) {
		case Ok(b): b;
		case Err(_): return 12;
	};
	if (emptyFramed.length != 4 || emptyFramed.getInt32(0) != 0)
		return 13;
	var emptyUnframed = switch Lz4.decompressFramed(emptyFramed) {
		case Ok(b): b;
		case Err(_): return 14;
	};
	if (emptyUnframed.length != 0)
		return 15;

	// Repetitive payload compresses well in both FAST and HIGH modes.
	var repetitive = Bytes.alloc(4096);
	var pattern = Bytes.ofString("haxeon-lz4-stdlib-test-pattern!!");
	for (i in 0...128)
		repetitive.blit(i * 32, pattern, 0, 32);

	var fastCompressed = switch Lz4.compress(repetitive, Lz4.FAST) {
		case Ok(b): b;
		case Err(_): return 20;
	};
	if (fastCompressed.length >= repetitive.length)
		return 21;
	var fastDecoded = switch Lz4.decompress(fastCompressed, repetitive.length) {
		case Ok(b): b;
		case Err(_): return 22;
	};
	if (fastDecoded.compare(repetitive) != 0)
		return 23;

	var highCompressed = switch Lz4.compress(repetitive, Lz4.HIGH) {
		case Ok(b): b;
		case Err(_): return 24;
	};
	if (highCompressed.length >= repetitive.length)
		return 25;
	var highDecoded = switch Lz4.decompress(highCompressed, repetitive.length) {
		case Ok(b): b;
		case Err(_): return 26;
	};
	if (highDecoded.compare(repetitive) != 0)
		return 27;

	// Framed round-trip with binary data (including NUL bytes) and large payload (> 64 KiB).
	var binary = Bytes.alloc(70000);
	var state = 0x12345678;
	for (i in 0...binary.length) {
		// Mix compressible runs with pseudo-random bytes.
		if ((i & 63) < 40) {
			binary.set(i, i & 7);
		} else {
			state = (state * 1664525 + 1013904223);
			binary.set(i, (state >>> 16) & 0xFF);
		}
	}
	var framed = switch Lz4.compressFramed(binary) {
		case Ok(b): b;
		case Err(_): return 30;
	};
	if (framed.getInt32(0) != binary.length)
		return 31;
	var unframed = switch Lz4.decompressFramed(framed) {
		case Ok(b): b;
		case Err(_): return 32;
	};
	if (unframed.length != binary.length || unframed.compare(binary) != 0)
		return 33;

	// Wrong uncompressedLength returns LengthMismatch or InvalidInput.
	switch Lz4.decompress(fastCompressed, repetitive.length + 10) {
		case Err(LengthMismatch(expected, actual)):
			if (expected != repetitive.length + 10 || actual != repetitive.length)
				return 34;
		default:
			return 35;
	}
	if (!isErr(Lz4.decompress(fastCompressed, 10)))
		return 36;

	// Common error cases on all targets.
	switch Lz4.decompress(Bytes.ofHex("10aa"), -1) {
		case Err(InvalidInput(_)):
		default:
			return 40;
	}
	switch Lz4.decompress(Bytes.alloc(0), 5) {
		case Err(Truncated):
		default:
			return 41;
	}
	switch Lz4.decompressFramed(Bytes.ofHex("010203")) {
		case Err(Truncated):
		default:
			return 43;
	}
	var negativeHeader = Bytes.alloc(4);
	negativeHeader.setInt32(0, -10);
	switch Lz4.decompressFramed(negativeHeader) {
		case Err(InvalidInput(_)):
		default:
			return 44;
	}
	// Corrupted LZ4 block (match offset 0).
	if (!isErr(Lz4.decompress(Bytes.ofHex("10aa0000"), 10)))
		return 45;

	// describe() returns non-empty messages.
	if (CompressionError.Truncated.describe() == ""
		|| CompressionError.Unsupported.describe() == ""
		|| CompressionError.LengthMismatch(10, 5).describe() == ""
		|| CompressionError.InvalidInput("bad").describe() != "bad"
		|| CompressionError.Failed("boom").describe() != "boom")
		return 46;

	return 42;
}

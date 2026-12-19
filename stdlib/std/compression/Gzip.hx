package std.compression;

import std.bytes.Bytes;
import std.compression.Deflate;

/*
 * RFC 1952 Gzip compression, decompression, and IEEE 802.3 CRC32 checksum, called as `Gzip.compress(bytes)`,
 * `Gzip.decompress(bytes)`, and `Gzip.crc32(bytes)` after `import std.compression.Gzip;`.
 */

#if !wasm
@:hlNative("haxeon_runtime", "__crc32")
internal extern function nativeCrc32(input:Bytes):Int;
#end

/** Compresses `input` into an RFC 1952 Gzip stream (10-byte header + raw DEFLATE + CRC32 + ISIZE). */
function compress(input:Bytes):Bytes {
	var raw = Deflate.compress(input);
	var checksum = crc32(input);
	var output = Bytes.alloc(10 + raw.length + 8);
	output.set(0, 0x1F);
	output.set(1, 0x8B);
	output.set(2, 0x08);
	output.set(3, 0x00);
	output.set(4, 0x00);
	output.set(5, 0x00);
	output.set(6, 0x00);
	output.set(7, 0x00);
	output.set(8, 0x00);
	output.set(9, 0xFF);
	if (raw.length > 0)
		output.blit(10, raw, 0, raw.length);
	var tail = 10 + raw.length;
	output.setInt32(tail, checksum);
	output.setInt32(tail + 4, input.length);
	return output;
}

/**
 * Decompresses an RFC 1952 Gzip stream, parsing optional header fields (FEXTRA, FNAME, FCOMMENT, FHCRC)
 * and verifying CRC32 and ISIZE trailers.
 */
function decompress(input:Bytes,
		maxOutputBytes:Int = Deflate.DEFAULT_MAX_OUTPUT_BYTES):Result<Bytes, CompressionError> {
	if (input.length < 18)
		return Err(Truncated);
	if (input.get(0) != 0x1F || input.get(1) != 0x8B)
		return Err(InvalidInput("invalid gzip magic bytes"));
	if (input.get(2) != 0x08)
		return Err(InvalidInput("unsupported gzip compression method"));
	var flg = input.get(3);
	if ((flg & 0xE0) != 0)
		return Err(InvalidInput("reserved gzip header flags set"));

	var pos = 10;
	var trailerStart = input.length - 8;

	// FEXTRA
	if ((flg & 0x04) != 0) {
		if (pos + 2 > trailerStart)
			return Err(Truncated);
		var xlen = input.get(pos) | (input.get(pos + 1) << 8);
		pos += 2;
		if (pos + xlen > trailerStart)
			return Err(Truncated);
		pos += xlen;
	}

	// FNAME (NUL-terminated)
	if ((flg & 0x08) != 0) {
		while (pos < trailerStart && input.get(pos) != 0)
			pos++;
		if (pos >= trailerStart)
			return Err(Truncated);
		pos++;
	}

	// FCOMMENT (NUL-terminated)
	if ((flg & 0x10) != 0) {
		while (pos < trailerStart && input.get(pos) != 0)
			pos++;
		if (pos >= trailerStart)
			return Err(Truncated);
		pos++;
	}

	// FHCRC (lower 16 bits of CRC32 of header bytes up to this point)
	if ((flg & 0x02) != 0) {
		if (pos + 2 > trailerStart)
			return Err(Truncated);
		var expectedHcrc = input.get(pos) | (input.get(pos + 1) << 8);
		var actualHcrc = crc32(input.sub(0, pos)) & 0xFFFF;
		if (actualHcrc != expectedHcrc)
			return Err(InvalidInput("gzip header CRC16 mismatch"));
		pos += 2;
	}

	var raw = input.sub(pos, trailerStart - pos);
	var output = try Deflate.decompress(raw, maxOutputBytes);

	var expectedCrc = input.getInt32(trailerStart);
	var actualCrc = crc32(output);
	if (actualCrc != expectedCrc)
		return Err(InvalidInput("gzip CRC32 checksum mismatch"));

	var expectedSize = input.getInt32(trailerStart + 4);
	if (output.length != expectedSize)
		return Err(LengthMismatch(expectedSize, output.length));

	return Ok(output);
}

/** Computes the IEEE 802.3 CRC32 checksum of `input`. */
function crc32(input:Bytes):Int {
	#if wasm
	return runtime.wasm.HaxeonDeflate.crc32(input);
	#else
	return nativeCrc32(input);
	#end
}

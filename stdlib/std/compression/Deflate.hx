package std.compression;

import std.RuntimeError;
import std.RuntimeErrorKind;
import std.bytes.Bytes;

/*
 * RFC 1951 raw DEFLATE and RFC 1950 Zlib compression and decompression, called as `Deflate.compress(bytes)` or
 * `Deflate.compressZlib(bytes)` after `import std.compression.Deflate;`.
 * Backed by the shared freestanding C kernel on both HashLink (`haxeon_runtime`) and Wasm (`deflate-runtime.wasm`).
 */

internal inline final SCRATCH_SIZE = 16384;

/** Default maximum decompressed output size (64 MiB). */
inline final DEFAULT_MAX_OUTPUT_BYTES = 67108864;

internal inline function maxCompressedSize(length:Int):Int
	return length <= 0 ? 2 : length + Math.trunc((length + 65534) / 65535) * 5;

#if !wasm
@:hlNative("haxeon_runtime", "__deflate_compress")
internal extern function nativeCompress(input:Bytes):Bytes;

@:hlNative("haxeon_runtime", "__deflate_decompress")
internal extern function nativeDecompress(input:Bytes, maxOutputBytes:Int):Null<Bytes>;

@:hlNative("haxeon_runtime", "__adler32")
internal extern function nativeAdler32(input:Bytes):Int;
#end

/** Compresses `input` into a raw RFC 1951 DEFLATE stream. */
function compress(input:Bytes):Bytes {
	#if wasm
	var capacity = maxCompressedSize(input.length);
	var output = Bytes.alloc(capacity);
	var scratch = Bytes.alloc(SCRATCH_SIZE);
	var written = runtime.wasm.HaxeonDeflate.compress(input, output, scratch);
	if (written < 0)
		throw new RuntimeError(RuntimeErrorKind.InvalidState, "DEFLATE compression failed");
	return written == capacity ? output : output.sub(0, written);
	#else
	return nativeCompress(input);
	#end
}

/** Decompresses a raw RFC 1951 DEFLATE stream, rejecting outputs larger than `maxOutputBytes`. */
function decompress(input:Bytes, maxOutputBytes:Int = DEFAULT_MAX_OUTPUT_BYTES):Result<Bytes, CompressionError> {
	if (maxOutputBytes < 0)
		return Err(InvalidInput("negative maxOutputBytes"));
	if (input.length == 0)
		return Err(Truncated);
	#if wasm
	var scratch = Bytes.alloc(SCRATCH_SIZE);
	var cap = input.length * 4;
	if (cap < 256)
		cap = 256;
	if (cap > maxOutputBytes)
		cap = maxOutputBytes;
	while (true) {
		var output = Bytes.alloc(cap);
		var decoded = runtime.wasm.HaxeonDeflate.decompress(input, output, scratch);
		if (decoded >= 0)
			return Ok(decoded == cap ? output : output.sub(0, decoded));
		if (decoded == -2) {
			if (cap >= maxOutputBytes)
				return Err(InvalidInput("decompressed output exceeds maxOutputBytes"));
			if (cap == 0) {
				cap = maxOutputBytes < 256 ? maxOutputBytes : 256;
			} else if (cap > Math.trunc(maxOutputBytes / 2)) {
				cap = maxOutputBytes;
			} else {
				cap *= 2;
			}
			continue;
		}
		return Err(InvalidInput("invalid or corrupted DEFLATE stream"));
	}
	#else
	var decoded = nativeDecompress(input, maxOutputBytes);
	if (decoded == null)
		return Err(InvalidInput("invalid or corrupted DEFLATE stream or output exceeds maxOutputBytes"));
	return Ok(decoded);
	#end
}

/** Compresses `input` into an RFC 1950 Zlib stream (2-byte header + raw DEFLATE + 4-byte big-endian Adler32). */
function compressZlib(input:Bytes):Bytes {
	var raw = compress(input);
	var checksum = adler32(input);
	var output = Bytes.alloc(2 + raw.length + 4);
	output.set(0, 0x78);
	output.set(1, 0x9C);
	if (raw.length > 0)
		output.blit(2, raw, 0, raw.length);
	var tail = 2 + raw.length;
	output.set(tail, (checksum >>> 24) & 0xFF);
	output.set(tail + 1, (checksum >>> 16) & 0xFF);
	output.set(tail + 2, (checksum >>> 8) & 0xFF);
	output.set(tail + 3, checksum & 0xFF);
	return output;
}

/** Decompresses an RFC 1950 Zlib stream, validating header, preset-dictionary flag, and Adler32 checksum. */
function decompressZlib(input:Bytes, maxOutputBytes:Int = DEFAULT_MAX_OUTPUT_BYTES):Result<Bytes, CompressionError> {
	if (input.length < 6)
		return Err(Truncated);
	var cmf = input.get(0);
	var flg = input.get(1);
	if (((cmf << 8) | flg) % 31 != 0)
		return Err(InvalidInput("invalid zlib header checksum"));
	if ((cmf & 0x0F) != 8)
		return Err(InvalidInput("unsupported zlib compression method"));
	if ((cmf >>> 4) > 7)
		return Err(InvalidInput("invalid zlib window size"));
	if ((flg & 0x20) != 0)
		return Err(InvalidInput("zlib preset dictionary is not supported"));
	var raw = input.sub(2, input.length - 6);
	var output = try decompress(raw, maxOutputBytes);
	var tail = input.length - 4;
	var expected = (input.get(tail) << 24)
		| (input.get(tail + 1) << 16)
		| (input.get(tail + 2) << 8)
		| input.get(tail + 3);
	var actual = adler32(output);
	if (actual != expected)
		return Err(InvalidInput("zlib Adler32 checksum mismatch"));
	return Ok(output);
}

/** Computes the RFC 1950 Adler32 checksum of `input`. */
function adler32(input:Bytes):Int {
	#if wasm
	return runtime.wasm.HaxeonDeflate.adler32(input);
	#else
	return nativeAdler32(input);
	#end
}

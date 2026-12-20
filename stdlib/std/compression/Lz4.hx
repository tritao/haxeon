package std.compression;

import std.bytes.Bytes;

/*
 * LZ4 block and length-framed compression, called as `Lz4.compress(bytes)` after `import std.compression.Lz4;`.
 * On HashLink, compression and decompression use the VM's native LZ4 library; on Wasm (`wasm32` and `wasm-gc`),
 * they use the statically linked freestanding C LZ4 runtime (`lz4-runtime.wasm`, zero host imports).
 */

/** LZ4's fast compression mode. */
inline final FAST = 0;

/** LZ4 HC's default level: near-best ratio at several times the speed. */
inline final HIGH = 9;

/** The worst-case LZ4 block size for an input of `length` bytes (`LZ4_compressBound`). */
inline function maxCompressedSize(length:Int):Int
	return length < 0 ? 0 : length + Math.trunc(length / 255) + 16;

/** Compresses `input` into a raw LZ4 block at `level` (`FAST` = 0, or 1 to 12 for LZ4 HC). */
function compress(input:Bytes, level:Int = 0):Result<Bytes, CompressionError> {
	if (input.length == 0)
		return Ok(Bytes.alloc(0));
	var capacity = maxCompressedSize(input.length);
	var block = Bytes.alloc(capacity);
	#if wasm
	var _ = level;
	var size = runtime.wasm.HaxeonLz4.compress(input, block, Bytes.alloc(16384));
	#else
	var size = compressNative(input.getData(), input.length, block.getData(), capacity, level);
	#end
	if (size <= 0)
		return Err(Failed("LZ4 compression failed"));
	return Ok(block.sub(0, size));
}

/** Decompresses a raw LZ4 block `input` whose uncompressed size is `uncompressedLength` bytes. */
function decompress(input:Bytes, uncompressedLength:Int):Result<Bytes, CompressionError>
	return decompressSlice(input, 0, input.length, uncompressedLength);

/**
 * Compresses `input` with a 4-byte little-endian uncompressed length prefix, so `decompressFramed` can decode it
 * without needing the caller to store the uncompressed length separately.
 */
function compressFramed(input:Bytes, level:Int = 0):Result<Bytes, CompressionError> {
	final compressed = try compress(input, level);
	var framed = Bytes.alloc(4 + compressed.length);
	framed.setInt32(0, input.length);
	if (compressed.length > 0)
		framed.blit(4, compressed, 0, compressed.length);
	return Ok(framed);
}

/** Decompresses bytes produced by `compressFramed`, reading the 4-byte little-endian uncompressed length header. */
function decompressFramed(input:Bytes):Result<Bytes, CompressionError> {
	if (input.length < 4)
		return Err(Truncated);
	final uncompressedLength = input.getInt32(0);
	if (uncompressedLength < 0)
		return Err(InvalidInput("negative uncompressed length in LZ4 frame"));
	return decompressSlice(input, 4, input.length - 4, uncompressedLength);
}

internal function decompressSlice(input:Bytes, offset:Int, length:Int,
		uncompressedLength:Int):Result<Bytes, CompressionError> {
	if (offset < 0 || length < 0 || length > input.length - offset)
		return Err(InvalidInput("LZ4 input slice is out of bounds"));
	if (uncompressedLength < 0)
		return Err(InvalidInput("negative uncompressed length"));
	if (length == 0)
		return uncompressedLength == 0 ? Ok(Bytes.alloc(0)) : Err(Truncated);
	var output = Bytes.alloc(uncompressedLength);
	#if wasm
	var slice = offset == 0 && length == input.length ? input : input.sub(offset, length);
	var decoded = runtime.wasm.HaxeonLz4.decompress(slice, output);
	#else
	var decoded = decompressNative(input.getData(), offset, length, output.getData(), uncompressedLength);
	#end
	if (decoded < 0)
		return Err(InvalidInput("invalid or corrupted LZ4 block"));
	if (decoded != uncompressedLength)
		return Err(LengthMismatch(uncompressedLength, decoded));
	return Ok(output);
}

#if !wasm
@:hlNative("std", "bytes_lz4_compress")
internal extern function compressNative(source:runtime.RawBytes, length:Int, target:runtime.RawBytes, capacity:Int,
		level:Int):Int;

@:hlNative("haxeon_runtime", "__store_lz4_decompress")
internal extern function decompressNative(source:runtime.RawBytes, offset:Int, length:Int, target:runtime.RawBytes,
		capacity:Int):Int;
#end

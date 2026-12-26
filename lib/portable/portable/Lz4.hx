package portable;

import haxe.Exception;
import haxe.io.Bytes;

/**
 * LZ4 blocks: a compressed HLB debug section's encoding, persisted query store bodies, and the profiler's data frames. On
 * HashLink, both compression and decompression use the LZ4 library the VM vendors; on other targets (the Haxe interpreter
 * included), decompression falls back to plain Haxe so every reader decodes.
 */
class Lz4 {
	/** LZ4 HC's default level: within a percent of its best ratio, at several times the speed. */
	public static inline final HIGH = 9;

	/** Balanced LZ4 HC level for between-build packed body caches: most of HC's ratio at ~3x the speed of level 9. */
	public static inline final COMPACT = 6;

	/** LZ4's fast mode. */
	public static inline final FAST = 0;

	/** The worst-case LZ4 block size for an input of `length` bytes (`LZ4_compressBound`). */
	public static inline function maxCompressedSize(length:Int):Int
		return length + Std.int(length / 255) + 16;

	/**
	 * The block of `bytes` at `level` (FAST, or 1 to 12 for LZ4 HC), or null without the HashLink natives (under the Haxe
	 * interpreter, which runs the bootstrap driver): the caller then stores the payload as it is.
	 */
	public static function compress(bytes:Bytes, level:Int):Null<Bytes> {
		#if hl
		var capacity = maxCompressedSize(bytes.length),
			block = Bytes.alloc(capacity),
			size = compressNative(bytes.getData(), bytes.length, block.getData(), capacity, level);
		if (size <= 0)
			throw new Exception("LZ4 compression failed");
		return block.sub(0, size);
		#else
		return null;
		#end
	}

	/**
	 * Compresses the first `length` bytes of `source` into `target` at `level` (FAST, or 1 to 12 for LZ4 HC), reusing caller-owned
	 * scratch buffers. Returns the compressed byte length (> 0) on success, or 0 when native LZ4 is unavailable or the output
	 * does not fit in `target`.
	 */
	public static function compressInto(source:Bytes, length:Int, target:Bytes, level:Int):Int {
		if (length < 0 || length > source.length)
			throw new Exception("Invalid LZ4 source");
		#if hl
		if (length == 0)
			return 0;
		return compressNative(source.getData(), length, target.getData(), target.length, level);
		#else
		return 0;
		#end
	}

	/** The `size` bytes that the block at `bytes[position, position + length)` decodes to; throws on a malformed block. */
	public static function decompress(bytes:Bytes, position:Int, length:Int, size:Int):Bytes {
		if (position < 0 || length < 0 || size < 0 || length > bytes.length - position)
			throw new Exception("Invalid LZ4 block");
		#if hl
		var output = Bytes.alloc(size);
		var decoded = decompressNative(bytes.getData(), position, length, output.getData(), size);
		if (decoded < 0)
			throw new Exception("Invalid LZ4 block");
		if (decoded != size)
			throw new Exception("LZ4 block does not decode to its size");
		return output;
		#else
		return decompressPure(bytes, position, length, size);
		#end
	}

	#if hl
	/**
	 * Decodes the block at `bytes[position, position + length)` into the `size` bytes at `target`, which the caller owns and which
	 * must hold them; throws on a malformed block.
	 */
	public static function decompressTo(bytes:Bytes, position:Int, length:Int, target:hl.Bytes, size:Int):Void {
		if (position < 0 || length < 0 || size < 0 || length > bytes.length - position)
			throw new Exception("Invalid LZ4 block");
		var decoded = decompressNative(bytes.getData(), position, length, target, size);
		if (decoded < 0)
			throw new Exception("Invalid LZ4 block");
		if (decoded != size)
			throw new Exception("LZ4 block does not decode to its size");
	}

	/**
	 * Decodes an LZ4 block of `prefixBytes + wordCount * 4` bytes into `target`, copying `prefixBytes` verbatim and untransposing
	 * the trailing `wordCount` 32-bit words from 4 byte planes (optionally inverse-zigzagged) with zero GC allocation.
	 */
	public static function decompressTranspose4To(bytes:Bytes, position:Int, length:Int, target:hl.Bytes,
			prefixBytes:Int, wordCount:Int, zigzag:Bool):Void {
		if (position < 0 || length < 0 || prefixBytes < 0 || wordCount < 0 || length > bytes.length - position)
			throw new Exception("Invalid LZ4 block");
		var expected = prefixBytes + wordCount * 4;
		var decoded = decompressTranspose4Native(bytes.getData(), position, length, target, prefixBytes, wordCount,
			zigzag);
		if (decoded < 0)
			throw new Exception("Invalid LZ4 block");
		if (decoded != expected)
			throw new Exception("LZ4 block does not decode to its size");
	}

	/**
	 * Decodes an LZ4 block of `quadCount * 8` bytes into `target`, untransposing 8 contiguous byte planes into little-endian
	 * 64-bit values with zero GC allocation.
	 */
	public static function decompressTranspose8To(bytes:Bytes, position:Int, length:Int, target:hl.Bytes,
			quadCount:Int):Void {
		if (position < 0 || length < 0 || quadCount < 0 || length > bytes.length - position)
			throw new Exception("Invalid LZ4 block");
		var expected = quadCount * 8;
		var decoded = decompressTranspose8Native(bytes.getData(), position, length, target, quadCount);
		if (decoded < 0)
			throw new Exception("Invalid LZ4 block");
		if (decoded != expected)
			throw new Exception("LZ4 block does not decode to its size");
	}
	#end

	/**
	 * Splits `wordCount` little-endian 32-bit words at `source[offset..]` into 4 contiguous byte planes at `target[targetOffset..]`,
	 * optionally zigzag-encoding each signed 32-bit word first so small positive and negative values place zeros in upper planes.
	 */
	public static function transpose4(source:Bytes, offset:Int, target:Bytes, targetOffset:Int, wordCount:Int,
			zigzag:Bool):Void {
		if (wordCount <= 0)
			return;
		if (offset < 0 || targetOffset < 0 || offset + wordCount * 4 > source.length
			|| targetOffset + wordCount * 4 > target.length)
			throw new Exception("Invalid transpose4 range");
		#if hl
		transpose4Native(source.getData(), offset, target.getData(), targetOffset, wordCount, zigzag);
		#else
		var p1 = targetOffset + wordCount,
			p2 = p1 + wordCount,
			p3 = p2 + wordCount;
		for (i in 0...wordCount) {
			var w = source.getInt32(offset + (i << 2));
			var v = zigzag ? ((w << 1) ^ (w >> 31)) : w;
			target.set(targetOffset + i, v & 0xFF);
			target.set(p1 + i, (v >>> 8) & 0xFF);
			target.set(p2 + i, (v >>> 16) & 0xFF);
			target.set(p3 + i, (v >>> 24) & 0xFF);
		}
		#end
	}

	/** Reassembles `wordCount` little-endian 32-bit words from 4 byte planes at `source[offset..]` into `target[targetOffset..]`. */
	public static function untranspose4(source:Bytes, offset:Int, target:Bytes, targetOffset:Int, wordCount:Int,
			zigzag:Bool):Void {
		if (wordCount <= 0)
			return;
		if (offset < 0 || targetOffset < 0 || offset + wordCount * 4 > source.length
			|| targetOffset + wordCount * 4 > target.length)
			throw new Exception("Invalid untranspose4 range");
		var p1 = offset + wordCount,
			p2 = p1 + wordCount,
			p3 = p2 + wordCount;
		for (i in 0...wordCount) {
			var v = source.get(offset + i) | (source.get(p1 + i) << 8) | (source.get(p2 + i) << 16)
				| (source.get(p3 + i) << 24);
			var w = zigzag ? ((v >>> 1) ^ -(v & 1)) : v;
			target.setInt32(targetOffset + (i << 2), w);
		}
	}

	/** Decodes an LZ4 block with `prefixBytes` raw prefix followed by `wordCount` 4-plane-transposed 32-bit words. */
	public static function decompressTranspose4(bytes:Bytes, position:Int, length:Int, prefixBytes:Int, wordCount:Int,
			zigzag:Bool):Bytes {
		if (position < 0 || length < 0 || prefixBytes < 0 || wordCount < 0 || length > bytes.length - position)
			throw new Exception("Invalid LZ4 block");
		var expected = prefixBytes + wordCount * 4;
		var output = Bytes.alloc(expected);
		if (expected == 0)
			return output;
		#if hl
		decompressTranspose4To(bytes, position, length, output.getData(), prefixBytes, wordCount, zigzag);
		#else
		var raw = decompressPure(bytes, position, length, expected);
		if (prefixBytes > 0)
			output.blit(0, raw, 0, prefixBytes);
		if (wordCount > 0)
			untranspose4(raw, prefixBytes, output, prefixBytes, wordCount, zigzag);
		#end
		return output;
	}

	/** Splits `quadCount` little-endian 64-bit values at `source[offset..]` into 8 contiguous byte planes at `target[targetOffset..]`. */
	public static function transpose8(source:Bytes, offset:Int, target:Bytes, targetOffset:Int, quadCount:Int):Void {
		if (quadCount <= 0)
			return;
		if (offset < 0 || targetOffset < 0 || offset + quadCount * 8 > source.length
			|| targetOffset + quadCount * 8 > target.length)
			throw new Exception("Invalid transpose8 range");
		#if hl
		transpose8Native(source.getData(), offset, target.getData(), targetOffset, quadCount);
		#else
		for (i in 0...quadCount) {
			var srcAt = offset + (i << 3);
			for (plane in 0...8)
				target.set(targetOffset + plane * quadCount + i, source.get(srcAt + plane));
		}
		#end
	}

	/** Pure-Haxe LZ4 block decoder used on non-HashLink targets and for cross-checking against the native decoder. */
	public static function decompressPure(bytes:Bytes, position:Int, length:Int, size:Int):Bytes {
		var end = position + length;
		if (position < 0 || length < 0 || size < 0 || length > bytes.length - position)
			throw new Exception("Invalid LZ4 block");
		if (length == 0) {
			if (size != 0)
				throw new Exception("Truncated LZ4 block");
			return Bytes.alloc(0);
		}
		var output = Bytes.alloc(size), at = position, written = 0;
		while (true) {
			if (at >= end)
				throw new Exception("Truncated LZ4 block");
			var token = bytes.get(at++), literals = token >>> 4;
			if (literals == 15) {
				var next = 255;
				while (next == 255) {
					if (at >= end)
						throw new Exception("Truncated LZ4 block");
					next = bytes.get(at++);
					if (literals > (end - at) - next || literals > (size - written) - next)
						throw new Exception("Invalid LZ4 literals");
					literals += next;
				}
			}
			if (literals > end - at || literals > size - written)
				throw new Exception("Invalid LZ4 literals");
			if (literals > 0) {
				output.blit(written, bytes, at, literals);
				at += literals;
				written += literals;
			}
			if (at == end)
				break;
			if (at + 2 > end)
				throw new Exception("Truncated LZ4 block");
			var offset = bytes.get(at) | (bytes.get(at + 1) << 8);
			at += 2;
			var match = (token & 15) + 4;
			if (match == 19) {
				var next = 255;
				while (next == 255) {
					if (at >= end)
						throw new Exception("Truncated LZ4 block");
					next = bytes.get(at++);
					if (match > (size - written) - next)
						throw new Exception("Invalid LZ4 match");
					match += next;
				}
			}
			if (offset == 0 || offset > written || match > size - written)
				throw new Exception("Invalid LZ4 match");
			if (offset >= match)
				output.blit(written, output, written - offset, match);
			else
				for (index in 0...match)
					output.set(written + index, output.get(written - offset + index));
			written += match;
		}
		if (written != size)
			throw new Exception("LZ4 block does not decode to its size");
		return output;
	}

	#if hl
	@:hlNative("std", "bytes_lz4_compress")
	static function compressNative(source:hl.Bytes, length:Int, target:hl.Bytes, capacity:Int, level:Int):Int
		return 0;

	@:hlNative("haxeon_runtime", "__store_lz4_decompress")
	static function decompressNative(source:hl.Bytes, offset:Int, length:Int, target:hl.Bytes, capacity:Int):Int
		return -1;

	@:hlNative("haxeon_runtime", "__store_transpose4")
	static function transpose4Native(source:hl.Bytes, offset:Int, target:hl.Bytes, targetOffset:Int, wordCount:Int,
			zigzag:Bool):Void {}

	@:hlNative("haxeon_runtime", "__store_lz4_decompress_transpose4")
	static function decompressTranspose4Native(source:hl.Bytes, offset:Int, length:Int, target:hl.Bytes,
			prefixBytes:Int, wordCount:Int, zigzag:Bool):Int
		return -1;

	@:hlNative("haxeon_runtime", "__store_transpose8")
	static function transpose8Native(source:hl.Bytes, offset:Int, target:hl.Bytes, targetOffset:Int,
			quadCount:Int):Void {}

	@:hlNative("haxeon_runtime", "__store_lz4_decompress_transpose8")
	static function decompressTranspose8Native(source:hl.Bytes, offset:Int, length:Int, target:hl.Bytes,
			quadCount:Int):Int
		return -1;
	#end
}

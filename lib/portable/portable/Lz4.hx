package portable;

import haxe.Exception;
import haxe.io.Bytes;

/**
 * LZ4 blocks: a compressed HLB debug section's encoding and the profiler's data frames. Compression is HashLink's native over
 * the LZ4 the VM vendors, so the compiler writes the same bytes whichever compiler built it; decompression is plain Haxe, so
 * every reader decodes, the Haxe interpreter included.
 */
class Lz4 {
	/** LZ4 HC's default level: within a percent of its best ratio, at several times the speed. */
	public static inline final HIGH = 9;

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
		var end = position + length;
		if (position < 0 || length < 0 || size < 0 || end > bytes.length)
			throw new Exception("Invalid LZ4 block");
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
	#end
}

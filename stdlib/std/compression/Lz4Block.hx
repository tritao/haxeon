package std.compression;

#if wasm
#error "std.compression.Lz4Block is not available on Wasm: use std.compression.Lz4"
#end
import runtime.RawBytes;
import std.bytes.Bytes;
import std.compression.Lz4;

/**
 * LZ4 blocks in buffers the caller owns, for a program that packs and unpacks many small records and cannot spend an allocation on
 * each: a compiler's stores, a cache, a wire format. `std.compression.Lz4` is the call for one value at a time. A malformed block
 * or a range outside its buffer throws.
 *
 * Numbers pack far better once their bytes are split into planes, all first bytes together, then all second bytes: `transpose4`
 * and `transpose8` do that before compressing, and `decompressTranspose4` and its siblings undo it as they decompress.
 */
class Lz4Block {
	/** LZ4 HC's default level: within a percent of its best ratio, at several times the speed. */
	public static inline final HIGH = 9;

	/** A balanced LZ4 HC level: most of HC's ratio at about 3 times the speed of `HIGH`. */
	public static inline final COMPACT = 6;

	/** LZ4's fast mode. */
	public static inline final FAST = 0;

	/** The worst-case LZ4 block size for an input of `length` bytes (`LZ4_compressBound`). */
	public static inline function maxCompressedSize(length:Int):Int
		return Lz4.maxCompressedSize(length);

	/** The block of `bytes` at `level` (`FAST`, or 1 to 12 for LZ4 HC). */
	public static function compress(bytes:Bytes, level:Int):Bytes {
		var capacity = maxCompressedSize(bytes.length),
			block = Bytes.alloc(capacity),
			size = Lz4.compressNative(bytes.getData(), bytes.length, block.getData(), capacity, level);
		if (size <= 0)
			throw Exception("LZ4 compression failed");
		return block.sub(0, size);
	}

	/**
	 * Compresses the first `length` bytes of `source` into `target` at `level` (`FAST`, or 1 to 12 for LZ4 HC). Returns the
	 * block's size, or 0 when it does not fit in `target` or `length` is 0.
	 */
	public static function compressInto(source:Bytes, length:Int, target:Bytes, level:Int):Int {
		if (length < 0 || length > source.length)
			throw Exception("Invalid LZ4 source");
		return length == 0 ? 0 : Lz4.compressNative(source.getData(), length, target.getData(), target.length, level);
	}

	/** The `size` bytes that the block at `bytes[position, position + length)` decodes to. */
	public static function decompress(bytes:Bytes, position:Int, length:Int, size:Int):Bytes {
		if (size < 0)
			throw Exception("Invalid LZ4 block");
		var output = Bytes.alloc(size);
		decompressTo(bytes, position, length, output.getData(), size);
		return output;
	}

	/**
	 * Decodes the block at `bytes[position, position + length)` into the `size` bytes at `target`, which the caller owns and
	 * which must hold them.
	 */
	public static function decompressTo(bytes:Bytes, position:Int, length:Int, target:RawBytes, size:Int):Void {
		checkBlock(bytes, position, length, size);
		checkDecoded(Lz4.decompressNative(bytes.getData(), position, length, target, size), size);
	}

	/**
	 * Decodes a block of `prefixBytes + wordCount * 4` bytes into `target`: the prefix as it is, then the 32-bit words put back
	 * together from the 4 byte planes `transpose4` made, with the `zigzag` it was given.
	 */
	public static function decompressTranspose4To(bytes:Bytes, position:Int, length:Int, target:RawBytes,
			prefixBytes:Int, wordCount:Int, zigzag:Bool):Void {
		checkBlock(bytes, position, length, prefixBytes);
		checkBlock(bytes, position, length, wordCount);
		checkDecoded(decompressTranspose4Native(bytes.getData(), position, length, target, prefixBytes, wordCount,
			zigzag), prefixBytes + wordCount * 4);
	}

	/** `decompressTranspose4To` into bytes of its own. */
	public static function decompressTranspose4(bytes:Bytes, position:Int, length:Int, prefixBytes:Int, wordCount:Int,
			zigzag:Bool):Bytes {
		checkBlock(bytes, position, length, prefixBytes);
		checkBlock(bytes, position, length, wordCount);
		var output = Bytes.alloc(prefixBytes + wordCount * 4);
		if (output.length > 0)
			decompressTranspose4To(bytes, position, length, output.getData(), prefixBytes, wordCount, zigzag);
		return output;
	}

	/** Decodes a block of `quadCount * 8` bytes into `target`: 64-bit values put back together from the planes of `transpose8`. */
	public static function decompressTranspose8To(bytes:Bytes, position:Int, length:Int, target:RawBytes,
			quadCount:Int):Void {
		checkBlock(bytes, position, length, quadCount);
		checkDecoded(decompressTranspose8Native(bytes.getData(), position, length, target, quadCount), quadCount * 8);
	}

	/**
	 * Splits `wordCount` little-endian 32-bit words of `source` from `offset` into 4 byte planes in `target` from `targetOffset`.
	 * With `zigzag` each is first folded so that small numbers of either sign leave the upper planes 0.
	 */
	public static function transpose4(source:Bytes, offset:Int, target:Bytes, targetOffset:Int, wordCount:Int,
			zigzag:Bool):Void {
		if (wordCount <= 0)
			return;
		checkPlanes(source, offset, target, targetOffset, wordCount, 4);
		transpose4Native(source.getData(), offset, target.getData(), targetOffset, wordCount, zigzag);
	}

	/** Splits `quadCount` little-endian 64-bit values of `source` from `offset` into 8 byte planes in `target` from `targetOffset`. */
	public static function transpose8(source:Bytes, offset:Int, target:Bytes, targetOffset:Int, quadCount:Int):Void {
		if (quadCount <= 0)
			return;
		checkPlanes(source, offset, target, targetOffset, quadCount, 8);
		transpose8Native(source.getData(), offset, target.getData(), targetOffset, quadCount);
	}

	static function checkBlock(bytes:Bytes, position:Int, length:Int, count:Int):Void {
		if (position < 0 || length < 0 || count < 0 || length > bytes.length - position)
			throw Exception("Invalid LZ4 block");
	}

	static function checkDecoded(decoded:Int, expected:Int):Void {
		if (decoded < 0)
			throw Exception("Invalid LZ4 block");
		if (decoded != expected)
			throw Exception("LZ4 block does not decode to its size");
	}

	static function checkPlanes(source:Bytes, offset:Int, target:Bytes, targetOffset:Int, count:Int, width:Int):Void {
		if (offset < 0 || targetOffset < 0 || count > Math.trunc((source.length - offset) / width)
			|| count > Math.trunc((target.length - targetOffset) / width))
			throw Exception("A range to transpose is outside its bytes");
	}

	@:hlNative("haxeon_runtime", "__store_transpose4")
	static extern function transpose4Native(source:RawBytes, offset:Int, target:RawBytes, targetOffset:Int,
			wordCount:Int,
			zigzag:Bool):Void;

	@:hlNative("haxeon_runtime", "__store_lz4_decompress_transpose4")
	static extern function decompressTranspose4Native(source:RawBytes, offset:Int, length:Int, target:RawBytes,
			prefixBytes:Int, wordCount:Int, zigzag:Bool):Int;

	@:hlNative("haxeon_runtime", "__store_transpose8")
	static extern function transpose8Native(source:RawBytes, offset:Int, target:RawBytes, targetOffset:Int,
			quadCount:Int):Void;

	@:hlNative("haxeon_runtime", "__store_lz4_decompress_transpose8")
	static extern function decompressTranspose8Native(source:RawBytes, offset:Int, length:Int, target:RawBytes,
			quadCount:Int):Int;
}

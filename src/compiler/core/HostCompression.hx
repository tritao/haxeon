package compiler.core;

#if !wasm
import std.compression.Lz4Block;
#end
import runtime.RawBytes;
import std.bytes.Bytes;

/**
 * Cross-target LZ4 block compression helpers for compiler code that also runs on Wasm,
 * where `std.compression.Lz4Block` is unavailable.
 */
class HostCompression {
	/** Whether LZ4 block compression is available on this target. */
	public static inline final available:Bool = #if wasm false #else true #end;

	/** LZ4 HC's default level. */
	public static inline final HIGH = 9;

	/** A balanced LZ4 HC level. */
	public static inline final COMPACT = 6;

	/** LZ4's fast mode. */
	public static inline final FAST = 0;

	public static inline function maxCompressedSize(length:Int):Int {
		#if wasm
		return 0;
		#else
		return Lz4Block.maxCompressedSize(length);
		#end
	}

	public static inline function compress(bytes:Bytes, level:Int):Null<Bytes> {
		#if wasm
		return null;
		#else
		return Lz4Block.compress(bytes, level);
		#end
	}

	public static inline function compressInto(source:Bytes, length:Int, target:Bytes, level:Int):Int {
		#if wasm
		return 0;
		#else
		return Lz4Block.compressInto(source, length, target, level);
		#end
	}

	public static inline function decompress(bytes:Bytes, position:Int, length:Int, size:Int):Bytes {
		#if wasm
		throw new InternalError("LZ4 block decompression is not available on Wasm");
		#else
		return Lz4Block.decompress(bytes, position, length, size);
		#end
	}

	public static inline function decompressTo(bytes:Bytes, position:Int, length:Int, target:RawBytes, size:Int):Void {
		#if wasm
		throw new InternalError("LZ4 block decompression is not available on Wasm");
		#else
		Lz4Block.decompressTo(bytes, position, length, target, size);
		#end
	}

	public static inline function decompressToSlab(bytes:Bytes, position:Int, length:Int, target:AtomicSlab,
			size:Int):Void {
		#if wasm
		throw new InternalError("LZ4 block decompression is not available on Wasm");
		#else
		Lz4Block.decompressTo(bytes, position, length, cast target.asBytes(), size);
		#end
	}

	public static inline function decompressTranspose4(bytes:Bytes, position:Int, length:Int, prefixBytes:Int,
			wordCount:Int, zigzag:Bool):Bytes {
		#if wasm
		throw new InternalError("LZ4 block decompression is not available on Wasm");
		#else
		return Lz4Block.decompressTranspose4(bytes, position, length, prefixBytes, wordCount, zigzag);
		#end
	}

	public static inline function decompressTranspose4To(bytes:Bytes, position:Int, length:Int, target:RawBytes,
			prefixBytes:Int, wordCount:Int, zigzag:Bool):Void {
		#if wasm
		throw new InternalError("LZ4 block decompression is not available on Wasm");
		#else
		Lz4Block.decompressTranspose4To(bytes, position, length, target, prefixBytes, wordCount, zigzag);
		#end
	}

	public static inline function decompressTranspose4ToSlab(bytes:Bytes, position:Int, length:Int, target:AtomicSlab,
			prefixBytes:Int, wordCount:Int, zigzag:Bool):Void {
		#if wasm
		throw new InternalError("LZ4 block decompression is not available on Wasm");
		#else
		Lz4Block.decompressTranspose4To(bytes, position, length, cast target.asBytes(), prefixBytes, wordCount,
			zigzag);
		#end
	}

	public static inline function decompressTranspose8ToSlab(bytes:Bytes, position:Int, length:Int, target:AtomicSlab,
			quadCount:Int):Void {
		#if wasm
		throw new InternalError("LZ4 block decompression is not available on Wasm");
		#else
		Lz4Block.decompressTranspose8To(bytes, position, length, cast target.asBytes(), quadCount);
		#end
	}

	public static inline function transpose4(source:Bytes, offset:Int, target:Bytes, targetOffset:Int,
			wordCount:Int, zigzag:Bool):Void {
		#if !wasm
		Lz4Block.transpose4(source, offset, target, targetOffset, wordCount, zigzag);
		#end
	}

	public static inline function transpose8(source:Bytes, offset:Int, target:Bytes, targetOffset:Int,
			quadCount:Int):Void {
		#if !wasm
		Lz4Block.transpose8(source, offset, target, targetOffset, quadCount);
		#end
	}
}

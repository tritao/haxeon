package runtime.memory;

/**
	Blocks of bytes the collector owns and frees, holding no managed pointers, and copies within them: storage for a
	`Span` that grows, as an array's does. Hold a block by its start (a span's `owner`): a pointer into its middle does
	not keep it alive. Offsets and sizes are in bytes.
 */
@:only(hl)
class CollectedBlocks {
	/** A block of `size` bytes, uninitialized; `castTo` reads it as other elements. */
	public static inline function allocate(size:Int):RawPtr<UInt8>
		return CollectedBlockNatives.alloc_bytes(size);

	/** Copies `size` bytes from `source` at `sourceAt` to `destination` at `destinationAt`; the ranges may overlap. */
	@:unsafe public static inline function copy<T>(destination:RawPtr<T>, destinationAt:Int, source:RawPtr<T>,
			sourceAt:Int, size:Int):Void
		CollectedBlockNatives.bytes_blit(destination.castTo(), destinationAt, source.castTo(), sourceAt, size);

	/** Sets `size` bytes of `destination` from `at` to `value`. */
	@:unsafe public static inline function fill<T>(destination:RawPtr<T>, at:Int, size:Int, value:Int):Void
		CollectedBlockNatives.bytes_fill(destination.castTo(), at, size, value);

	/** Frees `block` now, before the collector would: nothing may read it afterwards. */
	@:unsafe public static inline function free<T>(block:RawPtr<T>):Void
		CollectedBlockNatives.gc_free_block(block.castTo());
}

/** HashLink's standard library calls behind `CollectedBlocks`. */
@:hlNative("std")
private class CollectedBlockNatives {
	public static function alloc_bytes(size:Int):RawPtr<UInt8>
		return cast null;

	public static function bytes_blit(destination:RawPtr<UInt8>, destinationAt:Int, source:RawPtr<UInt8>, sourceAt:Int,
			size:Int):Void {}

	public static function bytes_fill(destination:RawPtr<UInt8>, at:Int, size:Int, value:Int):Void {}

	public static function gc_free_block(block:RawPtr<UInt8>):Void {}
}

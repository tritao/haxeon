package portable;

#if haxeon
import runtime.memory.RawPtr;

/**
 * Blocks of memory the collector owns and frees, holding no pointers, and copies within them (HashLink's standard library).
 * Hold a block by its start: a pointer into its middle does not keep it alive. Haxeon only: stock Haxe has no raw pointers.
 */
@:hlNative("std")
class GcBlocks {
	/** A block of `size` bytes, uninitialized. */
	public static function alloc_bytes(size:Int):RawPtr<Int>
		return cast null;

	/** Copies `length` bytes from `source` at `sourceAt` to `destination` at `destinationAt`; the ranges may overlap. */
	public static function bytes_blit(destination:RawPtr<Int>, destinationAt:Int, source:RawPtr<Int>, sourceAt:Int,
			length:Int):Void {}

	/** Sets `length` bytes of `destination` from `at` to `value`. */
	public static function bytes_fill(destination:RawPtr<Int>, at:Int, length:Int, value:Int):Void {}

	/** Frees `block` now, before the collector would: nothing may read it afterwards. */
	public static function gc_free_block(block:RawPtr<Int>):Void {}
}
#end

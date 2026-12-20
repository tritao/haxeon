package compiler.core;

#if haxeon
import runtime.memory.CollectedBlocks;
import runtime.memory.RawPtr;
#end

#if haxeon
/**
 * Zero-overhead handle to a pointer-free (`NOPTR`) collector slab allocated via `CollectedBlocks`.
 *
 * Encapsulates raw allocation, immediate release, aligned size rounding, bulk copy/fill, and typed
 * `UInt8` / `Int` / `haxe.Int64` element access with identical inline codegen to direct `RawPtr` operations.
 */
abstract AtomicSlab(RawPtr<UInt8>) from RawPtr < UInt8 > to RawPtr<UInt8> {
	/** A null (unallocated) slab handle. */
	public static inline function nullSlab():AtomicSlab {
		var p:RawPtr<UInt8> = RawPtr.nullPtr();
		return p;
	}

	/** Reinterprets a `RawPtr<Int>` as an `AtomicSlab`. */
	public static inline function fromInts(ptr:RawPtr<Int>):AtomicSlab {
		var p:RawPtr<UInt8> = ptr.castTo();
		return p;
	}

	/** Allocates a pointer-free collector block of `byteCount` bytes (uninitialized). */
	public static inline function alloc(byteCount:Int):AtomicSlab
		return CollectedBlocks.allocate(byteCount);

	/** Rounds `byteCount` up to the next multiple of 4 bytes. */
	public static inline function align4(byteCount:Int):Int
		return (byteCount + 3) & ~3;

	/** Rounds `byteCount` up to the next multiple of 8 bytes. */
	public static inline function align8(byteCount:Int):Int
		return (byteCount + 7) & ~7;

	/** Number of 32-bit `Int` slots needed to cover `byteCount` bytes (`(byteCount + 3) >> 2`). */
	public static inline function intSlotsForBytes(byteCount:Int):Int
		return (byteCount + 3) >> 2;

	/** Whether this slab handle is null (unallocated). */
	public inline function isNull():Bool
		return this.isNull();

	/** Returns this slab to the collector immediately; nothing may read it afterwards. */
	public inline function free():Void
		CollectedBlocks.free(this);

	/** Frees this slab if non-null and returns `nullSlab()`. */
	public inline function freeIfNonNull():AtomicSlab {
		if (!this.isNull())
			CollectedBlocks.free(this);
		return nullSlab();
	}

	/** Reinterprets this slab as a typed `RawPtr<UInt8>`. */
	public inline function asBytes():RawPtr<UInt8>
		return this;

	/** Reinterprets this slab as a typed `RawPtr<Int>`. */
	public inline function asInts():RawPtr<Int>
		return this.castTo();

	/** Reinterprets this slab as a typed `RawPtr<haxe.Int64>`. */
	public inline function asInt64s():RawPtr<haxe.Int64>
		return this.castTo();

	/** Reinterprets this slab as an untyped `RawPtr<Dynamic>` suitable for `Span.owner`. */
	public inline function asOwner():RawPtr<Dynamic>
		return this.castTo();

	/** Loads the unsigned byte at byte offset `index` as an `Int` (`0..255`). */
	public inline function getByte(index:Int):Int
		return (this.offset(index).load():Int);

	/** Stores the low 8 bits of `value` at byte offset `index`. */
	public inline function setByte(index:Int, value:Int):Void
		this.offset(index).store(cast value);

	/** Loads the 32-bit `Int` at `index` (in 4-byte units from the slab start). */
	public inline function getInt(index:Int):Int {
		var p:RawPtr<Int> = this.castTo();
		return p.offset(index).load();
	}

	/** Stores the 32-bit `Int` `value` at `index` (in 4-byte units from the slab start). */
	public inline function setInt(index:Int, value:Int):Void {
		var p:RawPtr<Int> = this.castTo();
		p.offset(index).store(value);
	}

	/** Loads the 64-bit `Int64` at `index` (in 8-byte units from the slab start). */
	public inline function getInt64(index:Int):haxe.Int64 {
		var p:RawPtr<haxe.Int64> = this.castTo();
		return p.offset(index).load();
	}

	/** Stores the 64-bit `Int64` `value` at `index` (in 8-byte units from the slab start). */
	public inline function setInt64(index:Int, value:haxe.Int64):Void {
		var p:RawPtr<haxe.Int64> = this.castTo();
		p.offset(index).store(value);
	}

	/** Copies `byteCount` bytes from `source` at `sourceByteOffset` into this slab at `destByteOffset`. */
	public inline function copyFrom(destByteOffset:Int, source:AtomicSlab, sourceByteOffset:Int, byteCount:Int):Void
		CollectedBlocks.copy(this, destByteOffset, source.asBytes(), sourceByteOffset, byteCount);

	/** Copies `byteCount` bytes from this slab at `sourceByteOffset` into `target` at `destByteOffset`. */
	public inline function copyToBytes(target:haxe.io.Bytes, destByteOffset:Int, sourceByteOffset:Int,
			byteCount:Int):Void
		CollectedBlocks.copy((cast target.getData():RawPtr<UInt8>), destByteOffset, this, sourceByteOffset, byteCount);

	/** Sets `byteCount` bytes starting at `byteOffset` to `value`. */
	public inline function fillBytes(byteOffset:Int, byteCount:Int, value:Int):Void
		CollectedBlocks.fill(this, byteOffset, byteCount, value);
}
#else
/** Stock-Haxe companion providing the alignment helpers shared with the `#if haxeon` `AtomicSlab`. */
class AtomicSlab {
	/** Rounds `byteCount` up to the next multiple of 4 bytes. */
	public static inline function align4(byteCount:Int):Int
		return (byteCount + 3) & ~3;

	/** Rounds `byteCount` up to the next multiple of 8 bytes. */
	public static inline function align8(byteCount:Int):Int
		return (byteCount + 7) & ~7;

	/** Number of 32-bit `Int` slots needed to cover `byteCount` bytes (`(byteCount + 3) >> 2`). */
	public static inline function intSlotsForBytes(byteCount:Int):Int
		return (byteCount + 3) >> 2;
}
#end

package compiler.core;

#if wasm
import std.bytes.Bytes;

/**
 * WebAssembly backing for `AtomicSlab`: a GC-managed `Bytes` buffer (Wasm-GC `(array i8)`).
 * Provides the exact same API as the HashLink `RawPtr<UInt8>` / `CollectedBlocks` implementation.
 */
abstract AtomicSlab(Null<Bytes>) from Null < Bytes > to Null<Bytes> {
	public static inline function nullSlab():AtomicSlab
		return cast null;

	public static inline function ofBytes(bytes:Bytes):AtomicSlab
		return cast bytes;

	public static inline function alloc(byteCount:Int):AtomicSlab
		return cast Bytes.alloc(byteCount <= 0 ? 0 : byteCount);

	public static inline function align4(byteCount:Int):Int
		return (byteCount + 3) & ~3;

	public static inline function align8(byteCount:Int):Int
		return (byteCount + 7) & ~7;

	public static inline function intSlotsForBytes(byteCount:Int):Int
		return (byteCount + 3) >> 2;

	public inline function isNull():Bool
		return this == null;

	public inline function free():Void {}

	public inline function freeIfNonNull():AtomicSlab
		return cast null;

	public inline function rawBytes():Bytes {
		var value = this;
		if (value == null)
			throw new InternalError("Attempted to access a null AtomicSlab");
		return value;
	}

	public inline function getByte(index:Int):Int
		return rawBytes().get(index);

	public inline function setByte(index:Int, value:Int):Void
		rawBytes().set(index, value & 0xff);

	public inline function getInt(index:Int):Int
		return rawBytes().getInt32(index << 2);

	public inline function setInt(index:Int, value:Int):Void
		rawBytes().setInt32(index << 2, value);

	public inline function getInt64(index:Int):Int64
		return rawBytes().getInt64(index << 3);

	public inline function setInt64(index:Int, value:Int64):Void
		rawBytes().setInt64(index << 3, value);

	public inline function copyFrom(destByteOffset:Int, source:AtomicSlab, sourceByteOffset:Int, byteCount:Int):Void {
		if (byteCount > 0)
			rawBytes().blit(destByteOffset, source.rawBytes(), sourceByteOffset, byteCount);
	}

	public inline function copyToBytes(target:Bytes, destByteOffset:Int, sourceByteOffset:Int,
			byteCount:Int):Void {
		if (byteCount > 0)
			target.blit(destByteOffset, rawBytes(), sourceByteOffset, byteCount);
	}

	public inline function fillBytes(byteOffset:Int, byteCount:Int, value:Int):Void {
		var data = rawBytes(), byte = value & 0xff;
		for (i in 0...byteCount)
			data.set(byteOffset + i, byte);
	}
}
#else
import runtime.memory.CollectedBlocks;
import runtime.memory.RawPtr;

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

	/** Where the contents of `bytes` lie, which `bytes` keeps. */
	public static inline function ofBytes(bytes:std.bytes.Bytes):AtomicSlab {
		var p:RawPtr<UInt8> = cast bytes.getData();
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
	public inline function asInt64s():RawPtr<Int64>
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
	public inline function getInt64(index:Int):Int64 {
		var p:RawPtr<Int64> = this.castTo();
		return p.offset(index).load();
	}

	/** Stores the 64-bit `Int64` `value` at `index` (in 8-byte units from the slab start). */
	public inline function setInt64(index:Int, value:Int64):Void {
		var p:RawPtr<Int64> = this.castTo();
		p.offset(index).store(value);
	}

	/** Copies `byteCount` bytes from `source` at `sourceByteOffset` into this slab at `destByteOffset`. */
	public inline function copyFrom(destByteOffset:Int, source:AtomicSlab, sourceByteOffset:Int, byteCount:Int):Void
		CollectedBlocks.copy(this, destByteOffset, source.asBytes(), sourceByteOffset, byteCount);

	/** Copies `byteCount` bytes from this slab at `sourceByteOffset` into `target` at `destByteOffset`. */
	public inline function copyToBytes(target:std.bytes.Bytes, destByteOffset:Int, sourceByteOffset:Int,
			byteCount:Int):Void
		CollectedBlocks.copy((cast target.getData():RawPtr<UInt8>), destByteOffset, this, sourceByteOffset, byteCount);

	/** Sets `byteCount` bytes starting at `byteOffset` to `value`. */
	public inline function fillBytes(byteOffset:Int, byteCount:Int, value:Int):Void
		CollectedBlocks.fill(this, byteOffset, byteCount, value);
}
#end

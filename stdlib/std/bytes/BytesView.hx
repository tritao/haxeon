package std.bytes;

#if !wasm
import runtime.memory.RawPtr;
#end
import std.bytes.BytesBounds.outsideBounds;

#if !wasm
/**
 * Where the memory of `bytes` is while it has its first `end` bytes; null once it was given back. Every backend writes it in place,
 * and it is asked each time, where the optimizer takes the length of one `Bytes` to stay as it is.
 */
@:hlNative("haxeon_runtime", "__bytes_held") @:noGc
internal extern function nativeHeld(bytes:Bytes, end:Int):RawPtr<UInt8>;
#end

/**
 * `length` bytes of memory another value owns, read where they lie: part of `Bytes` (`bytes.view()`), a mapped file
 * (`MappedFile.view()`) or an arena's allocation (`ArenaSlice.asView()`). Positions count from the view's start, numbers are
 * little-endian, and a position or range outside the view throws. Making, slicing and passing one copies no byte and makes no
 * object.
 *
 * A borrowed view (`@:borrowedView`): it stays in locals, arguments and results, and cannot be stored, converted to `Dynamic`,
 * or read after its memory ended where the compiler sees that (E1037). Where it does not, a read of a disposed file or of
 * an arena's memory given back throws; on Wasm, where that memory is the collector's, it reads what was there. `toBytes()`
 * makes a copy to keep.
 */
@:borrowedView
struct BytesView {
	/** What the bytes are read through. Whoever ends their memory leaves it empty, which each read asks (`at`). */
	internal final bytes:Bytes;

	/** Where in `bytes` the view starts. */
	internal final offset:Int;

	/** The number of bytes. */
	public final length:Int;

	@:noGc internal function new(bytes:Bytes, offset:Int, length:Int) {
		this.bytes = bytes;
		this.offset = offset;
		this.length = length;
	}

	/** The `length` bytes of `bytes` from `offset`; a range outside them throws. */
	@:noGc public static inline function of(bytes:Bytes, offset:Int, length:Int):BytesView {
		if (offset < 0 || length < 0 || length > bytes.length - offset)
			outsideBounds();
		return BytesView(bytes, offset, length);
	}

	#if !wasm
	/** The memory of an array of flat structs, as `Bytes.viewStructs` gives it, to read in place. */
	@:only(hl)
	public static function viewStructs<T:Portable>(values:Array<T>):BytesView {
		var bytes = Bytes.viewStructs<T>(values);
		return BytesView(bytes, 0, bytes.length);
	}
	#end

	/** Whether there are no bytes. */
	@:noGc public inline function isEmpty():Bool
		return length == 0;

	/** The byte at `position`. */
	@:noGc public inline function get(position:Int):Int
	#if wasm
		return bytes.get(at(position, 1));
	#else
	return unsafe {
		place<UInt8>(position, 1).load()
	};
	#end

	/** The signed 16-bit integer at `position`. */
	@:noGc public inline function getInt16(position:Int):Int
		return (getUInt16(position) << 16) >> 16;

	/** The unsigned 16-bit integer at `position`. */
	@:noGc public inline function getUInt16(position:Int):Int
	#if wasm
		return bytes.getUInt16(at(position, 2));
	#else
	return unsafe {
		place<UInt16>(position, 2).load()
	};
	#end

	/** The 32-bit integer at `position`. */
	@:noGc public inline function getInt32(position:Int):Int
	#if wasm
		return bytes.getInt32(at(position, 4));
	#else
	return unsafe {
		place<Int>(position, 4).load()
	};
	#end

	/** The 64-bit integer at `position`. */
	@:noGc public inline function getInt64(position:Int):Int64
	#if wasm
		return bytes.getInt64(at(position, 8));
	#else
	return unsafe {
		place<Int64>(position, 8).load()
	};
	#end

	/** The 32-bit float at `position`. */
	@:noGc public inline function getFloat32(position:Int):Float
	#if wasm
		return bytes.getFloat(at(position, 4));
	#else
	return unsafe {
		place<Float32>(position, 4).load()
	};
	#end

	/** The 64-bit float at `position`. */
	@:noGc public inline function getFloat64(position:Int):Float
	#if wasm
		return bytes.getDouble(at(position, 8));
	#else
	return unsafe {
		place<Float>(position, 8).load()
	};
	#end

	/** The flat value whose layout starts at `position`, as `Bytes.getStruct` reads one. */
	@:noGc public inline function getStruct<T:Portable>(position:Int):T
		return bytes.getStruct<T>(at(position, Bytes.sizeOf<T>()));

	/** The text the `count` bytes from `position` are in UTF-8. */
	public inline function getString(position:Int, count:Int):String
		return bytes.getString(at(position, count), count);

	/** The `count` bytes from `position`, as a view of the same memory. */
	@:noGc public inline function slice(position:Int, count:Int):BytesView
		return BytesView(bytes, within(position, count), count);

	/** Copies `count` bytes from `position` to `targetPosition` of `target`. */
	@:noGc public inline function copyTo(position:Int, target:Bytes, targetPosition:Int, count:Int):Void
		target.blit(targetPosition, bytes, at(position, count), count);

	/** A copy of the bytes, which may be kept. */
	public inline function toBytes():Bytes
		return bytes.sub(at(0, length), length);

	/**
	 * Where in `bytes` the `count` bytes to read from `position` of the view start. Throws when they are not all inside it, and when
	 * their memory was given back since the view was made: asked at each read, as any call may give it back.
	 */
	@:noGc inline function at(position:Int, count:Int):Int {
		var start = within(position, count);
		#if !wasm
		if (count > 0 && nativeHeld(bytes, offset + length).isNull())
			outsideBounds();
		#end
		return start;
	}

	#if !wasm
	/**
	 * Where the `count` bytes to read from `position` of the view are, one or more. Throws as `at` does, which it is for a read that
	 * loads its value itself: the runtime's accessors would check the same range again, and are calls on the JIT.
	 */
	@:noGc inline function place<V>(position:Int, count:Int):RawPtr<V> {
		if (position < 0 || position > length - count)
			outsideBounds();
		var held = nativeHeld(bytes, offset + length);
		if (held.isNull())
			outsideBounds();
		return unsafe {
			held.byteOffset(offset).byteOffset(position).castTo()
		};
	}
	#end

	/** Where in `bytes` the `count` bytes from `position` of the view start; throws when they are not all inside it. */
	@:noGc inline function within(position:Int, count:Int):Int {
		if (position < 0 || count < 0 || position > length - count)
			outsideBounds();
		return offset + position;
	}
}

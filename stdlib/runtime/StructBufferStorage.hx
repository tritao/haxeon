package runtime;

import std.Int64;
import std.bytes.Bytes;

/** Shared storage for generated HXI buffer abstracts; each abstract supplies its validated layout. */
class StructBufferStorage {
	static inline final MaxBytes = 268435456;

	/** The buffer's backing bytes: `capacity` structs of the abstract's stride each. */
	public var bytes(default, null):Bytes;

	/** How many structs are currently active in the buffer. */
	public var length(default, null):Int;

	/** How many structs the current backing storage can hold without reallocating. */
	public var capacity(default, null):Int;

	final stride:Int;
	final structSizeOffset:Int;
	final rootSlots:Int;

	/**
	 * Storage for `length` structs of `stride` bytes, zeroed, with each struct's size written at `structSizeOffset`
	 * when it is not negative. Root-bearing records pass their per-record `rootSlots` (> 0). Throws past 256 MiB.
	 */
	public function new(length:Int, stride:Int, structSizeOffset:Int, rootSlots:Int = 0) {
		if (stride <= 0 || rootSlots < 0 || length < 0 || length > MaxBytes / stride)
			throw new Exception("HXI packed buffer exceeds the 256 MiB safety limit");
		this.length = length;
		this.capacity = length;
		this.stride = stride;
		this.structSizeOffset = structSizeOffset;
		this.rootSlots = rootSlots;
		var raw = Bytes.alloc(length * stride);
		bytes = rootSlots > 0 ? StructBufferNative.structStorage(raw) : raw;
		initStructSizes(bytes, 0, length);
	}

	/** Where the struct `index` starts in `bytes`. Throws when `index` is outside `0...length`. */
	public function offset(index:Int):Int {
		if (index < 0 || index >= length) throw new Exception("HXI packed buffer index out of bounds");
		return index * stride;
	}

	/** Total root array length for the current capacity (`capacity * rootSlots + 1`). */
	public inline function rootSlotCount():Int
		return capacity * rootSlots + 1;

	/** Ensures backing storage holds at least `minCapacity` structs, preserving active elements `0...length`. */
	public function reserve(minCapacity:Int):Void {
		var maxCapacity = Math.trunc(MaxBytes / stride);
		if (minCapacity < 0 || minCapacity > maxCapacity)
			throw new Exception("HXI packed buffer exceeds the 256 MiB safety limit");
		if (minCapacity <= capacity)
			return;
		var nextCapacity = capacity == 0 ? 4 : capacity * 2;
		if (nextCapacity < minCapacity)
			nextCapacity = minCapacity;
		if (nextCapacity > maxCapacity)
			nextCapacity = maxCapacity;
		var nextRaw = Bytes.alloc(nextCapacity * stride);
		var nextBytes = rootSlots > 0 ? StructBufferNative.structStorage(nextRaw) : nextRaw;
		if (length > 0) {
			StructBufferNative.structCopy(nextBytes, 0, bytes, length * stride);
			if (rootSlots > 0) {
				var oldRoots = StructBufferNative.structGetRoots(bytes);
				if (oldRoots != null) {
					var newRoots:Array<Null<Bytes>> = [];
					newRoots.resize(nextCapacity * rootSlots + 1);
					var copyCount = length * rootSlots;
					if (copyCount + 1 > oldRoots.length)
						copyCount = oldRoots.length - 1;
					for (slot in 0...copyCount)
						newRoots[slot + 1] = oldRoots[slot + 1];
					StructBufferNative.structSetRoots(nextBytes, newRoots);
				}
			}
		}
		initStructSizes(nextBytes, length, nextCapacity);
		bytes = nextBytes;
		capacity = nextCapacity;
	}

	/**
	 * Sets the active element count to `newLength`, growing capacity if needed or zeroing truncated slots.
	 * Root-bearing buffers override `resize` to release managed roots before truncating.
	 */
	public function resize(newLength:Int):Void {
		if (newLength < 0 || newLength > MaxBytes / stride)
			throw new Exception("HXI packed buffer exceeds the 256 MiB safety limit");
		if (newLength > length) {
			if (newLength > capacity)
				reserve(newLength);
			length = newLength;
		} else if (newLength < length) {
			zeroSlots(newLength, length);
			length = newLength;
		}
	}

	/** Shrinks the active element count to `newLength`, zeroing removed slots while retaining capacity. */
	public function truncate(newLength:Int):Void {
		checkTruncate(newLength);
		finishTruncate(newLength);
	}

	/** Removes all active elements while retaining backing storage for reuse. */
	public inline function clear():Void
		truncate(0);

	/** Grows the active element count to `newLength` (>= `length`), reserving capacity as needed. */
	public function growTo(newLength:Int):Void {
		if (newLength < length || newLength > MaxBytes / stride)
			throw new Exception("HXI packed buffer exceeds the 256 MiB safety limit");
		if (newLength > capacity)
			reserve(newLength);
		length = newLength;
	}

	/** Validates `newLength` for `truncate`. */
	public function checkTruncate(newLength:Int):Void {
		if (newLength < 0 || newLength > length)
			throw new Exception("HXI packed buffer index out of bounds");
	}

	/** Clears managed root-array entries for elements in `[fromIndex...toIndex)`. */
	public function clearRootsRange(fromIndex:Int, toIndex:Int):Void {
		if (rootSlots <= 0 || fromIndex >= toIndex)
			return;
		var roots = StructBufferNative.structGetRoots(bytes);
		if (roots == null)
			return;
		var start = fromIndex * rootSlots + 1;
		var end = toIndex * rootSlots + 1;
		if (end > roots.length)
			end = roots.length;
		for (slot in start...end)
			roots[slot] = null;
	}

	/** Zeroes truncated slots `[newLength...length)`, restores `@struct_size`, and updates `length`. */
	public function finishTruncate(newLength:Int):Void {
		if (newLength < length) {
			zeroSlots(newLength, length);
			length = newLength;
		}
	}

	function initStructSizes(target:Bytes, fromIndex:Int, toIndex:Int):Void {
		if (structSizeOffset < 0)
			return;
		for (index in fromIndex...toIndex)
			StructBufferNative.setI32(target, index * stride + structSizeOffset, stride);
	}

	function zeroSlots(fromIndex:Int, toIndex:Int):Void {
		if (fromIndex >= toIndex)
			return;
		var pos = fromIndex * stride;
		var end = toIndex * stride;
		var zero = Int64.ofInt(0);
		while (pos + 8 <= end) {
			StructBufferNative.setI64(bytes, pos, zero);
			pos += 8;
		}
		while (pos + 4 <= end) {
			StructBufferNative.setI32(bytes, pos, 0);
			pos += 4;
		}
		while (pos < end) {
			bytes.set(pos, 0);
			pos++;
		}
		initStructSizes(bytes, fromIndex, toIndex);
	}
}

/** HXI fields use native byte order rather than the portable Bytes encoding. */
extern class StructBufferNative {
	/** Writes `value` as 4 bytes at `offset` of `bytes`, in the native byte order. */
	@:hlNative("haxeon_runtime", "setI32")
	static function setI32(bytes:Bytes, offset:Int, value:Int):Void;

	/** Writes `value` as 8 bytes at `offset` of `bytes`, in the native byte order. */
	@:hlNative("haxeon_runtime", "setI64")
	static function setI64(bytes:Bytes, offset:Int, value:Int64):Void;

	/** Copies `length` struct bytes (and HashLink kept pointers) into `bytes` at `offset`. */
	@:hlNative("haxeon_runtime", "structCopy")
	static function structCopy(bytes:Bytes, offset:Int, value:Bytes, length:Int):Void;

	/** Wraps `bytes` as root-capable structure storage. */
	@:hlNative("haxeon_runtime", "structStorage")
	static function structStorage(bytes:Bytes):Bytes;

	/** Reads the structure storage's root table, or null if none has been attached yet. */
	@:hlNative("haxeon_runtime", "structGetRoots")
	static function structGetRoots(bytes:Bytes):Null<Array<Null<Bytes>>>;

	/** Attaches a root table to structure storage. */
	@:hlNative("haxeon_runtime", "structSetRoots")
	static function structSetRoots(bytes:Bytes, roots:Array<Null<Bytes>>):Void;
}

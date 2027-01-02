package compiler.core;

#if wasm
import std.bytes.Bytes;

/**
 * A growable 1-byte unsigned column (discriminants/opcodes fitting in `0..255`),
 * backed by `std.bytes.Bytes` on Wasm.
 */
abstract ByteColumn(ByteColumnStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new ByteColumnStorage();

	inline function get_length():Int
		return this.length;

	@:arrayAccess
	public inline function get(index:Int):Int
		return this.get(index);

	@:arrayAccess
	public inline function set(index:Int, value:Int):Int
		return this.set(index, value);

	public inline function push(value:Int):Int
		return this.push(value);

	public inline function resize(length:Int):Void
		this.resize(length);

	public inline function truncate(length:Int):Void
		if (length < this.length)
			this.resize(length);

	public inline function reserve(capacity:Int):Void
		this.reserve(capacity);

	public inline function copy():ByteColumn
		return cast this.copy();

	public inline function assign(from:ByteColumn):Void
		this.assign(cast from);

	public inline function appendFrom(from:ByteColumn):Void
		this.appendFrom(cast from);

	public inline function release():Void
		this.release();

	public inline function writeTo(target:Bytes, at:Int):Void
		this.writeTo(target, at);

	public inline function writeToSlab(target:AtomicSlab, at:Int):Void
		this.writeTo(target.rawBytes(), at);

	public inline function assignSlab(source:AtomicSlab, at:Int, count:Int):Void
		this.assignBytes(source.rawBytes(), at, count);

	public static function ofBytes(bytes:Bytes, at:Int, count:Int):ByteColumn {
		if (at < 0 || count < 0 || at + count > bytes.length)
			throw new InternalError('A byte column of $count entries from $at is outside its ${bytes.length} bytes');
		var storage = new ByteColumnStorage();
		storage.take(bytes, at, count);
		return cast storage;
	}
}

private class ByteColumnStorage {
	static final EMPTY = Bytes.alloc(0);
	static inline final MAX_ENTRIES = 0x7FFFFFFF;

	var data:Bytes = EMPTY;
	public var length = 0;
	public var capacity = 0;

	public function new() {}

	public inline function get(index:Int):Int {
		if ((cast index:UInt32) >= (cast length:UInt32))
			throw new InternalError('A byte column of $length entries has no entry $index');
		return data.get(index);
	}

	public inline function set(index:Int, value:Int):Int {
		if ((cast index:UInt32) >= (cast length:UInt32))
			lengthen(index);
		data.set(index, value & 0xff);
		return value;
	}

	public inline function push(value:Int):Int {
		if (length >= capacity)
			grow(length + 1);
		data.set(length, value & 0xff);
		return ++length;
	}

	function grow(required:Int):Void {
		if (required <= capacity)
			return;
		var current = capacity > length ? capacity : length;
		var size = current < 8 ? 8 : current > MAX_ENTRIES - (current >> 1)
			? MAX_ENTRIES : current + (current >> 1);
		reserve(size < required ? required : size);
	}

	public function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (required > MAX_ENTRIES)
			throw new InternalError('A byte column cannot hold $required entries');
		var grown = Bytes.alloc(required);
		if (length > 0)
			grown.blit(0, data, 0, length);
		data = grown;
		capacity = required;
	}

	function lengthen(index:Int):Void {
		if (index < 0)
			throw new InternalError('A byte column of $length entries has no entry $index');
		resize(index + 1);
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw new InternalError('A byte column cannot be $required long');
		if (required > length) {
			grow(required);
			for (i in length...required)
				data.set(i, 0);
		}
		length = required;
	}

	public function assign(from:ByteColumnStorage):Void {
		grow(from.length);
		if (from.length > 0)
			data.blit(0, from.data, 0, from.length);
		length = from.length;
	}

	public function appendFrom(from:ByteColumnStorage):Void {
		var count = from.length;
		if (count == 0)
			return;
		var end = length + count;
		if (end > capacity)
			grow(end);
		data.blit(length, from.data, 0, count);
		length = end;
	}

	public function take(bytes:Bytes, at:Int, count:Int):Void {
		reserve(count);
		if (count > 0)
			data.blit(0, bytes, at, count);
		length = count;
	}

	public function writeTo(target:Bytes, at:Int):Void
		if (length > 0)
			target.blit(at, data, 0, length);

	public function assignBytes(source:Bytes, at:Int, count:Int):Void {
		if (count > capacity)
			reserve(count);
		if (count > 0)
			data.blit(0, source, at, count);
		length = count;
	}

	public function copy():ByteColumnStorage {
		var result = new ByteColumnStorage();
		if (length > 0) {
			result.reserve(length);
			result.data.blit(0, data, 0, length);
			result.length = length;
		}
		return result;
	}

	public function release():Void {
		data = EMPTY;
		length = 0;
		capacity = 0;
	}
}
#else
import runtime.memory.CollectedBlocks;
import runtime.memory.RawPtr;
import runtime.memory.Span;

/**
 * A growable 1-byte unsigned column (discriminants/opcodes fitting in `0..255`), storing 1 byte per entry
 * in a pointer-free collector block (`Span<UInt8>`).
 */
abstract ByteColumn(ByteColumnStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new ByteColumnStorage();

	inline function get_length():Int
		return this.length;

	@:arrayAccess
	public inline function get(index:Int):Int
		return this.get(index);

	@:arrayAccess
	public inline function set(index:Int, value:Int):Int
		return this.set(index, value);

	public inline function push(value:Int):Int
		return this.push(value);

	public inline function resize(length:Int):Void
		this.resize(length);

	public inline function truncate(length:Int):Void
		if (length < this.length)
			this.resize(length);

	public inline function reserve(capacity:Int):Void
		this.reserve(capacity);

	public inline function copy():ByteColumn
		return cast this.copy();

	public inline function assign(from:ByteColumn):Void
		this.assign(cast from);

	/** Appends all entries of `from` in one block copy. */
	public inline function appendFrom(from:ByteColumn):Void
		this.appendFrom(cast from);

	public inline function release():Void
		this.release();

	/** Copies the column's `length` bytes into `target` from byte `at`. */
	public inline function writeTo(target:std.bytes.Bytes, at:Int):Void
		this.writeTo(target, at);

	/** Copies the column's bytes to `target` from byte `at`, which must have room for them: a block of another layout. */
	public inline function writeToRaw(target:RawPtr<UInt8>, at:Int):Void
		this.writeToRaw(target, at);

	/** Makes the column hold the `count` bytes of `source` from byte `at`, copying them. */
	public inline function assignRaw(source:RawPtr<UInt8>, at:Int, count:Int):Void
		this.assignRaw(source, at, count);

	/** Copies the column's bytes to `target` from byte `at`, which must have room for them. */
	public inline function writeToSlab(target:AtomicSlab, at:Int):Void
		this.writeToRaw(target.asBytes(), at);

	/** Makes the column hold the `count` bytes of `source` from byte `at`, copying them. */
	public inline function assignSlab(source:AtomicSlab, at:Int, count:Int):Void
		this.assignRaw(source.asBytes(), at, count);

	/** A byte column of the `count` bytes of `bytes` from byte `at`, which must hold them: a stored column read as it lies. */
	public static function ofBytes(bytes:std.bytes.Bytes, at:Int, count:Int):ByteColumn {
		if (at < 0 || count < 0 || at + count > bytes.length)
			throw new InternalError('A byte column of $count entries from $at is outside its ${bytes.length} bytes');
		var storage = new ByteColumnStorage();
		storage.take(bytes, at, count);
		return cast storage;
	}
}

private class ByteColumnStorage extends Span<UInt8> {
	public var capacity = 0;

	static inline final MAX_ENTRIES = 0x7FFFFFFF;

	public function new()
		unsafe {
			super(RawPtr.nullPtr(), 0, RawPtr.nullPtr());
		}

	public inline function set(index:Int, value:Int):Int {
		if ((cast index:UInt32) >= (cast length:UInt32))
			lengthen(index);
		unsafe {
			base.offset(index).store(cast value);
		}
		return value;
	}

	public inline function push(value:Int):Int {
		if (length >= capacity)
			grow(length + 1);
		unsafe {
			base.offset(length).store(cast value);
		}
		return ++length;
	}

	function grow(required:Int):Void {
		if (required <= capacity)
			return;
		var current = capacity > length ? capacity : length;
		var size = current < 8 ? 8 : current > MAX_ENTRIES - (current >> 1)
			? MAX_ENTRIES : current + (current >> 1);
		reserve(size < required ? required : size);
	}

	public function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (required > MAX_ENTRIES)
			throw new InternalError('A byte column cannot hold $required entries');
		unsafe {
			var grown = CollectedBlocks.allocate(required), old = base;
			if (length > 0)
				CollectedBlocks.copy(grown, 0, base, 0, length);
			base = grown;
			owner = grown.castTo();
			if (capacity > 0)
				CollectedBlocks.free(old);
		}
		capacity = required;
	}

	function lengthen(index:Int):Void {
		if (index < 0)
			throw new InternalError('A byte column of $length entries has no entry $index');
		resize(index + 1);
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw new InternalError('A byte column cannot be $required long');
		if (required > length) {
			grow(required);
			unsafe {
				CollectedBlocks.fill(base, length, required - length, 0);
			}
		}
		length = required;
	}

	public function assign(from:ByteColumnStorage):Void {
		grow(from.length);
		if (from.length > 0)
			unsafe {
				CollectedBlocks.copy(base, 0, from.base, 0, from.length);
			}
		length = from.length;
	}

	public function appendFrom(from:ByteColumnStorage):Void {
		var count = from.length;
		if (count == 0)
			return;
		var end = length + count;
		if (end > capacity)
			grow(end);
		unsafe {
			CollectedBlocks.copy(base, length, from.base, 0, count);
		}
		length = end;
	}

	/** Holds the `count` entries of `bytes` from byte `at`, in a block of their size. */
	public function take(bytes:std.bytes.Bytes, at:Int, count:Int):Void {
		reserve(count);
		if (count > 0)
			unsafe {
				CollectedBlocks.copy(base, 0, (cast bytes.getData():RawPtr<UInt8>), at, count);
			}
		length = count;
	}

	public function writeTo(target:std.bytes.Bytes, at:Int):Void
		if (length > 0)
			unsafe {
				CollectedBlocks.copy((cast target.getData():RawPtr<UInt8>), at, base, 0, length);
			}

	public function writeToRaw(target:RawPtr<UInt8>, at:Int):Void
		if (length > 0)
			unsafe {
				CollectedBlocks.copy(target, at, base, 0, length);
			}

	public function assignRaw(source:RawPtr<UInt8>, at:Int, count:Int):Void {
		if (count > capacity)
			reserve(count);
		if (count > 0)
			unsafe {
				CollectedBlocks.copy(base, 0, source, at, count);
			}
		length = count;
	}

	public function copy():ByteColumnStorage {
		var result = new ByteColumnStorage();
		if (length > 0) {
			result.reserve(length);
			unsafe {
				CollectedBlocks.copy(result.base, 0, base, 0, length);
			}
			result.length = length;
		}
		return result;
	}

	public function release():Void {
		if (capacity > 0)
			unsafe {
				CollectedBlocks.free(base);
			}
		base = RawPtr.nullPtr();
		owner = RawPtr.nullPtr();
		length = 0;
		capacity = 0;
	}
}
#end

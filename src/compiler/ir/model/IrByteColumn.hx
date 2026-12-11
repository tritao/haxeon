package compiler.ir.model;

import compiler.core.InternalError;
#if haxeon
import runtime.memory.CollectedBlocks;
import runtime.memory.RawPtr;
import runtime.memory.Span;
#end

/**
 * A growable 1-byte unsigned column (opcodes, which fit in `0..255`) for the builders and readers of an `IrBody`,
 * storing 1 byte per entry in a pointer-free collector block (`Span<UInt8>` on Haxeon,
 * `Array<Int>` on stock Haxe).
 */
@:nullSafety(Strict)
abstract IrByteColumn(IrByteColumnStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new IrByteColumnStorage();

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

	public inline function copy():IrByteColumn
		return cast this.copy();

	public inline function assign(from:IrByteColumn):Void
		this.assign(cast from);

	/** Appends all entries of `from` in one block copy. */
	public inline function appendFrom(from:IrByteColumn):Void
		this.appendFrom(cast from);

	public inline function release():Void
		this.release();

	/** Copies the column's `length` bytes into `target` from byte `at`. */
	public inline function writeTo(target:haxe.io.Bytes, at:Int):Void
		this.writeTo(target, at);

	#if haxeon
	/** Copies the column's bytes to `target` from byte `at`, which must have room for them: a block of another layout. */
	public inline function writeToRaw(target:RawPtr<UInt8>, at:Int):Void
		this.writeToRaw(target, at);

	/** Makes the column hold the `count` bytes of `source` from byte `at`, copying them. */
	public inline function assignRaw(source:RawPtr<UInt8>, at:Int, count:Int):Void
		this.assignRaw(source, at, count);
	#end

	/** A byte column of the `count` bytes of `bytes` from byte `at`, which must hold them: a stored column read as it lies. */
	public static function ofBytes(bytes:haxe.io.Bytes, at:Int, count:Int):IrByteColumn {
		if (at < 0 || count < 0 || at + count > bytes.length)
			throw new InternalError('An IR byte column of $count entries from $at is outside its ${bytes.length} bytes');
		#if haxeon
		var storage = new IrByteColumnStorage();
		storage.take(bytes, at, count);
		return cast storage;
		#else
		var column = new IrByteColumn();
		column.resize(count);
		for (index in 0...count)
			column[index] = bytes.get(at + index);
		return column;
		#end
	}
}

#if haxeon
@:nullSafety(Strict)
private class IrByteColumnStorage extends Span<UInt8> {
	public var capacity = 0;

	static inline final MAX_ENTRIES = 0x7FFFFFFF;

	public function new()
		super(RawPtr.nullPtr(), 0, RawPtr.nullPtr());

	public inline function set(index:Int, value:Int):Int {
		if ((cast index:UInt32) >= (cast length:UInt32))
			lengthen(index);
		base.offset(index).store(cast value);
		return value;
	}

	public inline function push(value:Int):Int {
		if (length >= capacity)
			grow(length + 1);
		base.offset(length).store(cast value);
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
			throw new InternalError('An IR byte column cannot hold $required entries');
		var grown = CollectedBlocks.allocate(required), old = base;
		if (length > 0)
			CollectedBlocks.copy(grown, 0, base, 0, length);
		base = grown;
		owner = grown.castTo();
		if (capacity > 0)
			CollectedBlocks.free(old);
		capacity = required;
	}

	function lengthen(index:Int):Void {
		if (index < 0)
			throw new InternalError('An IR byte column of $length entries has no entry $index');
		resize(index + 1);
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw new InternalError('An IR byte column cannot be $required long');
		if (required > length) {
			grow(required);
			CollectedBlocks.fill(base, length, required - length, 0);
		}
		length = required;
	}

	public function assign(from:IrByteColumnStorage):Void {
		grow(from.length);
		if (from.length > 0)
			CollectedBlocks.copy(base, 0, from.base, 0, from.length);
		length = from.length;
	}

	public function appendFrom(from:IrByteColumnStorage):Void {
		var count = from.length;
		if (count == 0)
			return;
		var end = length + count;
		if (end > capacity)
			grow(end);
		CollectedBlocks.copy(base, length, from.base, 0, count);
		length = end;
	}

	/** Holds the `count` entries of `bytes` from byte `at`, in a block of their size. */
	public function take(bytes:haxe.io.Bytes, at:Int, count:Int):Void {
		reserve(count);
		if (count > 0)
			CollectedBlocks.copy(base, 0, (bytes.getData():RawPtr<UInt8>), at, count);
		length = count;
	}

	public function writeTo(target:haxe.io.Bytes, at:Int):Void
		if (length > 0)
			CollectedBlocks.copy((target.getData():RawPtr<UInt8>), at, base, 0, length);

	public function writeToRaw(target:RawPtr<UInt8>, at:Int):Void
		if (length > 0)
			CollectedBlocks.copy(target, at, base, 0, length);

	public function assignRaw(source:RawPtr<UInt8>, at:Int, count:Int):Void {
		if (count > capacity)
			reserve(count);
		if (count > 0)
			CollectedBlocks.copy(base, 0, source, at, count);
		length = count;
	}

	public function copy():IrByteColumnStorage {
		var result = new IrByteColumnStorage();
		if (length > 0) {
			result.reserve(length);
			CollectedBlocks.copy(result.base, 0, base, 0, length);
			result.length = length;
		}
		return result;
	}

	public function release():Void {
		if (capacity > 0)
			CollectedBlocks.free(base);
		base = RawPtr.nullPtr();
		owner = RawPtr.nullPtr();
		length = 0;
		capacity = 0;
	}
}

#else
private class IrByteColumnStorage {
	final values:Array<Int> = [];

	public var length(get, never):Int;

	public function new() {}

	inline function get_length():Int
		return values.length;

	public inline function get(index:Int):Int
		return values[index];

	public inline function set(index:Int, value:Int):Int
		return values[index] = value;

	public inline function push(value:Int):Int
		return values.push(value);

	public function resize(length:Int):Void
		values.resize(length);

	public function reserve(capacity:Int):Void {}

	public function assign(from:IrByteColumnStorage):Void {
		values.resize(from.length);
		for (index in 0...from.length)
			values[index] = from.values[index];
	}

	public function appendFrom(from:IrByteColumnStorage):Void {
		var count = from.length;
		if (count == 0)
			return;
		var start = values.length;
		values.resize(start + count);
		for (index in 0...count)
			values[start + index] = from.values[index];
	}

	public function copy():IrByteColumnStorage {
		var result = new IrByteColumnStorage();
		result.assign(this);
		return result;
	}

	public function writeTo(target:haxe.io.Bytes, at:Int):Void
		for (index in 0...values.length)
			target.set(at + index, values[index]);

	public function release():Void
		values.truncate(0);
}
#end

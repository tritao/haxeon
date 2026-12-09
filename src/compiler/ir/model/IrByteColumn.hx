package compiler.ir.model;

import compiler.core.InternalError;
#if haxeon
import runtime.memory.RawPtr;
import runtime.memory.Span;
#end

/**
 * A 1-byte unsigned column of an `IrBody` (used for `opcodes`, which fit in `0..255`),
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

	public inline function copy():IrByteColumn
		return cast this.copy();

	public inline function assign(from:IrByteColumn):Void
		this.assign(cast from);

	public inline function release():Void
		this.release();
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

	function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (required > MAX_ENTRIES)
			throw new InternalError('An IR byte column cannot hold $required entries');
		var grown = ByteGcBlocks.alloc_bytes(required), old = base;
		if (length > 0)
			ByteGcBlocks.bytes_blit(grown, 0, base, 0, length);
		base = grown;
		owner = grown.castTo();
		if (capacity > 0)
			ByteGcBlocks.gc_free_block(old);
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
			ByteGcBlocks.bytes_fill(base, length, required - length, 0);
		}
		length = required;
	}

	public function assign(from:IrByteColumnStorage):Void {
		grow(from.length);
		if (from.length > 0)
			ByteGcBlocks.bytes_blit(base, 0, from.base, 0, from.length);
		length = from.length;
	}

	public function copy():IrByteColumnStorage {
		var result = new IrByteColumnStorage();
		if (length > 0) {
			result.reserve(length);
			ByteGcBlocks.bytes_blit(result.base, 0, base, 0, length);
			result.length = length;
		}
		return result;
	}

	public function release():Void {
		if (capacity > 0)
			ByteGcBlocks.gc_free_block(base);
		base = RawPtr.nullPtr();
		owner = RawPtr.nullPtr();
		length = 0;
		capacity = 0;
	}
}

@:hlNative("std")
private class ByteGcBlocks {
	public static function alloc_bytes(size:Int):RawPtr<UInt8>
		return cast null;

	public static function bytes_blit(destination:RawPtr<UInt8>, destinationAt:Int, source:RawPtr<UInt8>,
			sourceAt:Int, length:Int):Void {}

	public static function bytes_fill(destination:RawPtr<UInt8>, at:Int, length:Int, value:Int):Void {}

	public static function gc_free_block(block:RawPtr<UInt8>):Void {}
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

	public function assign(from:IrByteColumnStorage):Void {
		values.resize(from.length);
		for (index in 0...from.length)
			values[index] = from.values[index];
	}

	public function copy():IrByteColumnStorage {
		var result = new IrByteColumnStorage();
		result.assign(this);
		return result;
	}

	public function release():Void
		values.truncate(0);
}
#end

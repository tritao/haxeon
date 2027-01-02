package std.collections;

import std.RuntimeError;
import std.RuntimeErrorKind;
#if !wasm
import runtime.memory.CollectedBlocks;
import runtime.memory.RawPtr;
import runtime.memory.Span;
#end

/**
 * A growable column of 32-bit integers stored in a pointer-free collector block.
 *
 * On HashLink, storage is backed by `runtime.memory.CollectedBlocks` and `runtime.memory.Span<Int>` so the garbage
 * collector never scans the elements and indexed reads check bounds and load in place. On Wasm, storage falls back to
 * `Array<Int>` with identical semantics.
 */
abstract IntColumn(IntColumnStorage) {
	/** How many integers are held. */
	public var length:Int {
		inline get return this.length;
	}

	/** An empty integer column. */
	public inline function new()
		this = IntColumnStorage();

	/** Returns the entry at `index`; throws `RuntimeError` if `index` is out of bounds. */
	@:arrayAccess
	public inline function get(index:Int):Int
		return this.get(index);

	/**
	 * Sets the entry at `index` to `value` and returns `value`.
	 * An index at or past `length` lengthens the column and zero-fills any gap; a negative index throws `RuntimeError`.
	 */
	@:arrayAccess
	public inline function set(index:Int, value:Int):Int
		return this.set(index, value);

	/** Appends `value` and returns the new length. */
	public inline function push(value:Int):Int
		return this.push(value);

	/** Sets the length to `length`, zero-filling any new entries. Throws `RuntimeError` if `length` is negative. */
	public inline function resize(length:Int):Void
		this.resize(length);

	/** Keeps at most the first `length` entries; leaves the column unchanged if already shorter. */
	public inline function truncate(length:Int):Void
		if (length < this.length)
			this.resize(length);

	/** Ensures room for at least `capacity` entries without growing again. */
	public inline function reserve(capacity:Int):Void
		this.reserve(capacity);

	/** Returns an independent copy of this column. */
	public inline function copy():IntColumn
		return cast this.copy();

	/** Replaces this column's contents with a copy of `from`. */
	public inline function assign(from:IntColumn):Void
		this.assign(cast from);

	/** Appends all entries of `from` to this column in one bulk copy. */
	public inline function appendFrom(from:IntColumn):Void
		this.appendFrom(cast from);

	/** Empties the column and immediately frees its backing block when exclusively owned. */
	public inline function release():Void
		this.release();

	/** Iterates over the entries in order. */
	public inline function iterator():IntColumnIterator
		return IntColumnIterator(cast this);

	/** Creates a column initialized with the elements of `values`. */
	public static function of(values:Array<Int>):IntColumn {
		var column = IntColumn();
		column.resize(values.length);
		for (index in 0...values.length)
			column[index] = values[index];
		return column;
	}
}

#if !wasm
private class IntColumnStorage extends Span<Int> {
	public var capacity = 0;

	/** The most entries a block holds so its byte size fits in a signed 32-bit `Int`. */
	static inline final MAX_ENTRIES = 0x1FFFFFFF;

	public function new()
		unsafe {
			super(RawPtr.nullPtr(), 0, RawPtr.nullPtr());
		}

	public inline function set(index:Int, value:Int):Int {
		if ((cast index:UInt32) >= (cast length:UInt32))
			lengthen(index);
		unsafe {
			base.offset(index).store(value);
		}
		return value;
	}

	public inline function push(value:Int):Int {
		if (length >= capacity)
			grow(length + 1);
		unsafe {
			base.offset(length).store(value);
		}
		return ++length;
	}

	public function appendFrom(from:IntColumnStorage):Void {
		var count = from.length;
		if (count == 0)
			return;
		var end = length + count;
		if (end > capacity)
			grow(end);
		unsafe {
			CollectedBlocks.copy(base, length * 4, from.base, 0, count * 4);
		}
		length = end;
	}

	function grow(required:Int):Void {
		if (required <= capacity)
			return;
		var current = capacity > length ? capacity : length;
		var size = current < 4 ? 4 : current > MAX_ENTRIES - (current >> 1)
			? MAX_ENTRIES : current + (current >> 1);
		reserve(size < required ? required : size);
	}

	public function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (required > MAX_ENTRIES)
			throw RuntimeError(RuntimeErrorKind.InvalidLength,
				'IntColumn cannot hold $required entries');
		unsafe {
			var grown:RawPtr<Int> = CollectedBlocks.allocate(required * 4).castTo();
			var old = base;
			if (length > 0)
				CollectedBlocks.copy(grown, 0, base, 0, length * 4);
			base = grown;
			owner = grown.castTo();
			if (capacity > 0)
				CollectedBlocks.free(old);
		}
		capacity = required;
	}

	function lengthen(index:Int):Void {
		if (index < 0)
			throw RuntimeError(RuntimeErrorKind.IndexOutOfBounds,
				'IntColumn index $index is out of bounds for length $length');
		resize(index + 1);
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw RuntimeError(RuntimeErrorKind.InvalidLength,
				'IntColumn length $required is negative');
		if (required > length) {
			grow(required);
			unsafe {
				CollectedBlocks.fill(base, length * 4, (required - length) * 4, 0);
			}
		}
		length = required;
	}

	public function assign(from:IntColumnStorage):Void {
		if (from == this)
			return;
		grow(from.length);
		if (from.length > 0)
			unsafe {
				CollectedBlocks.copy(base, 0, from.base, 0, from.length * 4);
			}
		length = from.length;
	}

	public function copy():IntColumnStorage {
		var result = IntColumnStorage();
		if (length > 0) {
			result.reserve(length);
			unsafe {
				CollectedBlocks.copy(result.base, 0, base, 0, length * 4);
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
#else
private class IntColumnStorage {
	final values:Array<Int> = [];

	public var length:Int {
		inline get return values.length;
	}

	public function new() {}

	public inline function get(index:Int):Int
		return values[index];

	public function set(index:Int, value:Int):Int {
		if (index < 0)
			throw RuntimeError(RuntimeErrorKind.IndexOutOfBounds,
				'IntColumn index $index is out of bounds for length ${values.length}');
		if (index >= values.length)
			values.resize(index + 1, 0);
		values[index] = value;
		return value;
	}

	public inline function push(value:Int):Int
		return values.push(value);

	public function appendFrom(from:IntColumnStorage):Void {
		var count = from.length;
		if (count == 0)
			return;
		var start = values.length;
		values.resize(start + count, 0);
		for (index in 0...count)
			values[start + index] = from.values[index];
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw RuntimeError(RuntimeErrorKind.InvalidLength,
				'IntColumn length $required is negative');
		if (required > values.length)
			values.resize(required, 0);
		else if (required < values.length)
			values.truncate(required);
	}

	public function reserve(capacity:Int):Void {
		if (capacity > values.length)
			values.reserve(capacity);
	}

	public function assign(from:IntColumnStorage):Void {
		if (from == this)
			return;
		resize(from.length);
		for (index in 0...from.length)
			values[index] = from.values[index];
	}

	public function copy():IntColumnStorage {
		var result = IntColumnStorage();
		result.assign(this);
		return result;
	}

	public function release():Void
		values.truncate(0);
}
#end

/** Forward iterator over an `IntColumn`, returned by `IntColumn.iterator()`. */
final class IntColumnIterator {
	final column:IntColumn;
	var index = 0;

	/** Creates an iterator positioned at the start of `column`. */
	public inline function new(column:IntColumn)
		this.column = column;

	/** Whether another integer is available. */
	public inline function hasNext():Bool
		return index < column.length;

	/** Returns the next integer and advances the iterator. */
	public inline function next():Int
		return column[index++];
}

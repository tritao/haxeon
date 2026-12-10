package compiler.ir.model;

import compiler.core.InternalError;
#if haxeon
import runtime.memory.CollectedBlocks;
import runtime.memory.RawPtr;
import runtime.memory.Span;
#end

/**
 * A column of an `IrBody`: 32-bit integers in a block of memory the collector owns, which holds no pointers
 * (`docs/design/IR_CORE_COLUMNS.md`, step 7). A block is copied, written and read as it lies, so a body's columns can be
 * packed into one block and written by copying it.
 *
 * On Haxeon the storage is a span (`runtime.memory.Span`), so a read checks its index against the length and loads in
 * place in one operation, as an array read does (ADR 0029); growing gives the column a larger block. On stock Haxe the
 * storage is an `Array<Int>`, with the same operations.
 */
@:nullSafety(Strict)
abstract IrColumn(IrColumnStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new IrColumnStorage();

	inline function get_length():Int
		return this.length;

	/** Entry `index`; one outside the column raises an out-of-bounds error. */
	@:arrayAccess
	public inline function get(index:Int):Int
		return this.get(index);

	/** Sets entry `index`; one at or past the end lengthens the column, as an array's does, the entries between it made 0. */
	@:arrayAccess
	public inline function set(index:Int, value:Int):Int
		return this.set(index, value);

	public inline function push(value:Int):Int
		return this.push(value);

	/** Appends 2 entries in one capacity check. */
	public inline function push2(a:Int, b:Int):Void
		this.push2(a, b);

	/** Appends 3 entries in one capacity check. */
	public inline function push3(a:Int, b:Int, c:Int):Void
		this.push3(a, b, c);

	/** Appends 4 entries in one capacity check. */
	public inline function push4(a:Int, b:Int, c:Int, d:Int):Void
		this.push4(a, b, c, d);

	/** Appends 5 entries in one capacity check. */
	public inline function push5(a:Int, b:Int, c:Int, d:Int, e:Int):Void
		this.push5(a, b, c, d, e);

	/** Appends 7 entries in one capacity check. */
	public inline function push7(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int, g:Int):Void
		this.push7(a, b, c, d, e, f, g);

	/** Appends all entries of `from` in one block copy. */
	public inline function appendFrom(from:IrColumn):Void
		this.appendFrom(cast from);

	/** Makes the column `length` long; new entries are 0. */
	public inline function resize(length:Int):Void
		this.resize(length);

	/** Keeps the first `length` entries, as an array's `truncate` does: a column no longer than that is left as it is. */
	public inline function truncate(length:Int):Void
		if (length < this.length)
			this.resize(length);

	/** Room for `capacity` entries without growing again, for a writer that knows how many it will push. */
	public inline function reserve(capacity:Int):Void
		this.reserve(capacity);

	public inline function copy():IrColumn
		return cast this.copy();

	/** Makes the column hold what `from` holds, copying the block. */
	public inline function assign(from:IrColumn):Void
		this.assign(cast from);

	/** Makes the column hold the `count` entries of `from` starting at `start`, copying the slice. */
	public inline function assignSlice(from:IrColumn, start:Int, count:Int):Void
		this.assignSlice(cast from, start, count);

	/**
	 * Empties the column and gives its block back to the collector at once, for the holder of its only reference: no other column
	 * may share the block. On stock Haxe it empties the column.
	 */
	public inline function release():Void
		this.release();

	/** Removes `count` entries from `start`. */
	public inline function splice(start:Int, count:Int):Void
		this.splice(start, count);

	public inline function insert(at:Int, value:Int):Void
		this.insert(at, value);

	/** Inserts 3 entries at `at` in one shift. */
	public inline function insert3(at:Int, a:Int, b:Int, c:Int):Void
		this.insert3(at, a, b, c);

	/** Whether this column owns its own block (`capacity > 0`), rather than slicing a shared slab (`capacity == 0`). */
	public inline function isOwned():Bool
		return this.isOwned();

	/** Whether this column has unused trailing capacity (`capacity > length`). */
	public inline function hasSpareCapacity():Bool
		return this.hasSpareCapacity();

	/**
	 * Frees the shared slab owned by a packed slice (`capacity == 0 && length > 0`) and returns true if a slab was freed;
	 * otherwise releases an owned column (`capacity > 0`) and returns false.
	 */
	public inline function releaseOrFreeSlab(slabFreed:Bool):Bool
		return this.releaseOrFreeSlab(slabFreed);

	public inline function iterator():IrColumnIterator
		return new IrColumnIterator(cast this);

	/** Copies the column's `length` little-endian 32-bit integers into `target` from byte `at`. */
	public inline function writeTo(target:haxe.io.Bytes, at:Int):Void
		this.writeTo(target, at);

	/** Copies `count` little-endian 32-bit integers starting at `start` into `target` from byte `at`. */
	public inline function writeSliceTo(start:Int, count:Int, target:haxe.io.Bytes, at:Int):Void
		this.writeSliceTo(start, count, target, at);

	/** A column holding `values`. */
	/**
	 * A column of the `count` little-endian 32-bit integers of `bytes` from byte `at`, which must hold them: a stored column
	 * read as it lies, in one copy.
	 */
	public static function ofBytes(bytes:haxe.io.Bytes, at:Int, count:Int):IrColumn {
		if (at < 0 || count < 0 || at + count * 4 > bytes.length)
			throw new InternalError('An IR column of $count entries from $at is outside its ${bytes.length} bytes');
		#if haxeon
		var storage = new IrColumnStorage();
		storage.take(bytes, at, count);
		return cast storage;
		#else
		var column = new IrColumn();
		column.resize(count);
		for (index in 0...count)
			column[index] = bytes.getInt32(at + index * 4);
		return column;
		#end
	}

	public static function of(values:Array<Int>):IrColumn {
		var column = new IrColumn();
		column.resize(values.length);
		for (index in 0...values.length)
			column[index] = values[index];
		return column;
	}
}

#if haxeon
/** What an `IrColumn` is on Haxeon: a span over a block of its own, which `owner` and `base` both start. */
@:nullSafety(Strict)
private class IrColumnStorage extends Span<Int> {
	public var capacity = 0;

	/** The most entries a block holds: its size in bytes is an Int. */
	static inline final MAX_ENTRIES = 0x1FFFFFFF;

	public function new()
		super(RawPtr.nullPtr(), 0, RawPtr.nullPtr());

	public inline function set(index:Int, value:Int):Int {
		if ((cast index:UInt32) >= (cast length:UInt32))
			lengthen(index);
		base.offset(index).store(value);
		return value;
	}

	public inline function push(value:Int):Int {
		if (length >= capacity)
			grow(length + 1);
		base.offset(length).store(value);
		return ++length;
	}

	public inline function push2(a:Int, b:Int):Void {
		var end = length + 2;
		if (end > capacity)
			grow(end);
		var p = base.offset(length);
		p.store(a);
		p.offset(1).store(b);
		length = end;
	}

	public inline function push3(a:Int, b:Int, c:Int):Void {
		var end = length + 3;
		if (end > capacity)
			grow(end);
		var p = base.offset(length);
		p.store(a);
		p.offset(1).store(b);
		p.offset(2).store(c);
		length = end;
	}

	public inline function push4(a:Int, b:Int, c:Int, d:Int):Void {
		var end = length + 4;
		if (end > capacity)
			grow(end);
		var p = base.offset(length);
		p.store(a);
		p.offset(1).store(b);
		p.offset(2).store(c);
		p.offset(3).store(d);
		length = end;
	}

	public inline function push5(a:Int, b:Int, c:Int, d:Int, e:Int):Void {
		var end = length + 5;
		if (end > capacity)
			grow(end);
		var p = base.offset(length);
		p.store(a);
		p.offset(1).store(b);
		p.offset(2).store(c);
		p.offset(3).store(d);
		p.offset(4).store(e);
		length = end;
	}

	public inline function push7(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int, g:Int):Void {
		var end = length + 7;
		if (end > capacity)
			grow(end);
		var p = base.offset(length);
		p.store(a);
		p.offset(1).store(b);
		p.offset(2).store(c);
		p.offset(3).store(d);
		p.offset(4).store(e);
		p.offset(5).store(f);
		p.offset(6).store(g);
		length = end;
	}

	public function appendFrom(from:IrColumnStorage):Void {
		var count = from.length;
		if (count == 0)
			return;
		var end = length + count;
		if (end > capacity)
			grow(end);
		CollectedBlocks.copy(base, length * 4, from.base, 0, count * 4);
		length = end;
	}

	/**
	 * Room for `required` entries, growing by half again, as an array does: growing an entry at a time costs a constant per
	 * entry, and a column built that way keeps less spare room than doubling leaves.
	 */
	function grow(required:Int):Void {
		if (required <= capacity)
			return;
		var current = capacity > length ? capacity : length;
		var size = current < 4 ? 4 : current > MAX_ENTRIES - (current >> 1)
			? MAX_ENTRIES : current + (current >> 1);
		reserve(size < required ? required : size);
	}

	/** Room for exactly `required` entries, when it has less: for a copy, which keeps no spare room. */
	public function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (required > MAX_ENTRIES)
			throw new InternalError('An IR column cannot hold $required entries');
		var grown:RawPtr<Int> = CollectedBlocks.allocate(required * 4).castTo(), old = base;
		if (length > 0)
			CollectedBlocks.copy(grown, 0, base, 0, length * 4);
		base = grown;
		owner = grown.castTo();
		// A block the column made (it had room) is its alone, as `release` says: it goes back now, not at the next collection.
		if (capacity > 0)
			CollectedBlocks.free(old);
		capacity = required;
	}

	/** Lengthens the column to hold entry `index`, the new entries 0. */
	function lengthen(index:Int):Void {
		if (index < 0)
			throw new InternalError('An IR column of $length entries has no entry $index');
		resize(index + 1);
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw new InternalError('An IR column cannot be $required long');
		if (required > length) {
			grow(required);
			CollectedBlocks.fill(base, length * 4, (required - length) * 4, 0);
		}
		length = required;
	}

	public function assign(from:IrColumnStorage):Void {
		grow(from.length);
		if (from.length > 0)
			CollectedBlocks.copy(base, 0, from.base, 0, from.length * 4);
		length = from.length;
	}

	public function assignSlice(from:IrColumnStorage, start:Int, count:Int):Void {
		if (count == 0) {
			length = 0;
			return;
		}
		reserve(count);
		CollectedBlocks.copy(base, 0, from.base, start * 4, count * 4);
		length = count;
	}

	/** Holds the `count` entries of `bytes` from byte `at`, in a block of their size. */
	public function take(bytes:haxe.io.Bytes, at:Int, count:Int):Void {
		reserve(count);
		if (count > 0)
			CollectedBlocks.copy(base, 0, (bytes.getData():RawPtr<Int>), at, count * 4);
		length = count;
	}

	/** Copies the column's entries into `target` from byte `at`. */
	public function writeTo(target:haxe.io.Bytes, at:Int):Void
		if (length > 0)
			CollectedBlocks.copy((target.getData():RawPtr<Int>), at, base, 0, length * 4);

	/** Copies `count` entries starting at `start` into `target` from byte `at`. */
	public function writeSliceTo(start:Int, count:Int, target:haxe.io.Bytes, at:Int):Void
		if (count > 0)
			CollectedBlocks.copy((target.getData():RawPtr<Int>), at, base, start * 4, count * 4);

	public function copy():IrColumnStorage {
		var result = new IrColumnStorage();
		if (length > 0) {
			result.reserve(length);
			CollectedBlocks.copy(result.base, 0, base, 0, length * 4);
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

	public inline function isOwned():Bool
		return capacity > 0;

	public inline function hasSpareCapacity():Bool
		return capacity > length;

	public function releaseOrFreeSlab(slabFreed:Bool):Bool {
		var freed = slabFreed;
		if (capacity > 0)
			CollectedBlocks.free(base);
		else if (!freed && length > 0) {
			CollectedBlocks.free(owner);
			freed = true;
		}
		base = RawPtr.nullPtr();
		owner = RawPtr.nullPtr();
		length = 0;
		capacity = 0;
		return freed;
	}

	public function splice(start:Int, count:Int):Void {
		if (start < 0 || count < 0 || start + count > length)
			throw new InternalError('An IR column of $length entries has no entries $start...${start + count}');
		CollectedBlocks.copy(base, start * 4, base, (start + count) * 4, (length - start - count) * 4);
		length -= count;
	}

	public function insert(at:Int, value:Int):Void {
		if (at < 0 || at > length)
			throw new InternalError('An IR column of $length entries cannot take an entry at $at');
		grow(length + 1);
		CollectedBlocks.copy(base, (at + 1) * 4, base, at * 4, (length - at) * 4);
		base.offset(at).store(value);
		length++;
	}

	public function insert3(at:Int, a:Int, b:Int, c:Int):Void {
		if (at < 0 || at > length)
			throw new InternalError('An IR column of $length entries cannot take 3 entries at $at');
		grow(length + 3);
		if (at < length)
			CollectedBlocks.copy(base, (at + 3) * 4, base, at * 4, (length - at) * 4);
		var p = base.offset(at);
		p.store(a);
		p.offset(1).store(b);
		p.offset(2).store(c);
		length += 3;
	}

	/** A slice of `slab` starting at `offset` entries with `count` entries copied from `source` (`capacity = 0`, owned by `slab`). */
	public static function sliceFrom(slab:RawPtr<Int>, offset:Int, source:IrColumnStorage):IrColumnStorage {
		var result = new IrColumnStorage();
		var count = source.length;
		result.owner = slab.castTo();
		result.base = slab.offset(offset);
		result.length = count;
		if (count > 0)
			CollectedBlocks.copy(result.base, 0, source.base, 0, count * 4);
		return result;
	}

	/** An uninitialized slice of `slab` starting at `offset` entries with `count` entries (`capacity = 0`, owned by `slab`). */
	public static function reserveSliceFrom(slab:RawPtr<Int>, offset:Int, count:Int):IrColumnStorage {
		var result = new IrColumnStorage();
		result.owner = slab.castTo();
		result.base = slab.offset(offset);
		result.length = count;
		return result;
	}
}

/**
 * Packs a group of `IrColumn`s into one contiguous pointer-free collector block (`Span` slices sharing one `owner`),
 * eliminating per-column allocation overhead and GC size-class fragmentation.
 */
@:nullSafety(Strict)
class IrColumnPacker {
	var slab:RawPtr<Int>;
	var cursor = 0;

	public function new(totalEntries:Int) {
		if (totalEntries > 0x1FFFFFFF)
			throw new InternalError('Packed IR columns cannot hold $totalEntries entries');
		slab = totalEntries > 0 ? CollectedBlocks.allocate(totalEntries * 4).castTo() : RawPtr.nullPtr();
	}

	public function pack(source:IrColumn):IrColumn {
		var storage:IrColumnStorage = cast source;
		var count = storage.length;
		if (count == 0)
			return new IrColumn();
		var offset = cursor;
		cursor += count;
		return cast IrColumnStorage.sliceFrom(slab, offset, storage);
	}

	/** Reserves `count` entries in the slab and returns a slice of length `count` (`capacity = 0`, owned by `slab`). */
	public function reserveSlice(count:Int):IrColumn {
		if (count == 0)
			return new IrColumn();
		var offset = cursor;
		cursor += count;
		return cast IrColumnStorage.reserveSliceFrom(slab, offset, count);
	}

	/** Gives the packed block back to the collector at once, for the sole owner of its slices. */
	public function release():Void {
		if (cursor > 0) {
			CollectedBlocks.free(slab);
			slab = RawPtr.nullPtr();
			cursor = 0;
		}
	}
}

#else

/** What an `IrColumn` is on stock Haxe: an array. */
private class IrColumnStorage {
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

	public inline function push2(a:Int, b:Int):Void {
		values.push(a);
		values.push(b);
	}

	public inline function push3(a:Int, b:Int, c:Int):Void {
		values.push(a);
		values.push(b);
		values.push(c);
	}

	public inline function push4(a:Int, b:Int, c:Int, d:Int):Void {
		values.push(a);
		values.push(b);
		values.push(c);
		values.push(d);
	}

	public inline function push5(a:Int, b:Int, c:Int, d:Int, e:Int):Void {
		values.push(a);
		values.push(b);
		values.push(c);
		values.push(d);
		values.push(e);
	}

	public inline function push7(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int, g:Int):Void {
		values.push(a);
		values.push(b);
		values.push(c);
		values.push(d);
		values.push(e);
		values.push(f);
		values.push(g);
	}

	public function appendFrom(from:IrColumnStorage):Void {
		var count = from.length;
		if (count == 0)
			return;
		var start = values.length;
		values.resize(start + count);
		for (index in 0...count)
			values[start + index] = from.values[index];
	}

	public function resize(length:Int):Void
		values.resize(length);

	public function reserve(capacity:Int):Void {}

	public function assign(from:IrColumnStorage):Void {
		values.resize(from.length);
		for (index in 0...from.length)
			values[index] = from.values[index];
	}

	public function assignSlice(from:IrColumnStorage, start:Int, count:Int):Void {
		values.resize(count);
		for (index in 0...count)
			values[index] = from.values[start + index];
	}

	public function writeTo(target:haxe.io.Bytes, at:Int):Void
		for (index in 0...values.length)
			target.setInt32(at + index * 4, values[index]);

	public function writeSliceTo(start:Int, count:Int, target:haxe.io.Bytes, at:Int):Void
		for (index in 0...count)
			target.setInt32(at + index * 4, values[start + index]);

	public function copy():IrColumnStorage {
		var result = new IrColumnStorage();
		result.assign(this);
		return result;
	}

	public function release():Void
		values.truncate(0);

	public inline function isOwned():Bool
		return false;

	public inline function hasSpareCapacity():Bool
		return false;

	public function releaseOrFreeSlab(slabFreed:Bool):Bool {
		values.truncate(0);
		return slabFreed;
	}

	public function splice(start:Int, count:Int):Void
		values.splice(start, count);

	public function insert(at:Int, value:Int):Void
		values.insert(at, value);

	public function insert3(at:Int, a:Int, b:Int, c:Int):Void {
		values.insert(at, c);
		values.insert(at, b);
		values.insert(at, a);
	}
}

/** Stock-Haxe fallback: copies each column individually. */
@:nullSafety(Strict)
class IrColumnPacker {
	public function new(_:Int) {}

	public inline function pack(source:IrColumn):IrColumn
		return source.copy();

	public function reserveSlice(count:Int):IrColumn {
		var col = new IrColumn();
		col.resize(count);
		return col;
	}

	public inline function release():Void {}
}
#end

/** The entries of an `IrColumn`, in order. */
@:nullSafety(Strict)
class IrColumnIterator {
	final column:IrColumn;
	var index = 0;

	public inline function new(column:IrColumn)
		this.column = column;

	public inline function hasNext():Bool
		return index < column.length;

	public inline function next():Int
		return column[index++];
}

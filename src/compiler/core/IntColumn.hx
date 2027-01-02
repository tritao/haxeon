package compiler.core;

#if wasm
import std.bytes.Bytes;

/**
 * A growable column of 32-bit integers backed by `std.bytes.Bytes` on Wasm.
 */
abstract IntColumn(IntColumnStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new IntColumnStorage();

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

	public inline function push2(a:Int, b:Int):Void
		this.push2(a, b);

	public inline function push3(a:Int, b:Int, c:Int):Void
		this.push3(a, b, c);

	public inline function push4(a:Int, b:Int, c:Int, d:Int):Void
		this.push4(a, b, c, d);

	public inline function push5(a:Int, b:Int, c:Int, d:Int, e:Int):Void
		this.push5(a, b, c, d, e);

	public inline function push6(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int):Void
		this.push6(a, b, c, d, e, f);

	public inline function appendFrom(from:IntColumn):Void
		this.appendFrom(cast from);

	public inline function resize(length:Int):Void
		this.resize(length);

	public inline function truncate(length:Int):Void
		if (length < this.length)
			this.resize(length);

	public inline function reserve(capacity:Int):Void
		this.reserve(capacity);

	public inline function copy():IntColumn
		return cast this.copy();

	public inline function assign(from:IntColumn):Void
		this.assign(cast from);

	public inline function assignSlice(from:IntColumn, start:Int, count:Int):Void
		this.assignSlice(cast from, start, count);

	public inline function release():Void
		this.release();

	public inline function keepCold():Void {}

	public inline function splice(start:Int, count:Int):Void
		this.splice(start, count);

	public inline function insert(at:Int, value:Int):Void
		this.insert(at, value);

	public inline function insert3(at:Int, a:Int, b:Int, c:Int):Void
		this.insert3(at, a, b, c);

	public inline function iterator():IntColumnIterator
		return new IntColumnIterator(cast this);

	public inline function writeTo(target:Bytes, at:Int):Void
		this.writeTo(target, at);

	public inline function writeSliceTo(start:Int, count:Int, target:Bytes, at:Int):Void
		this.writeSliceTo(start, count, target, at);

	public inline function writeToSlab(target:AtomicSlab, at:Int):Void
		this.writeTo(target.rawBytes(), at << 2);

	public inline function assignSlab(source:AtomicSlab, at:Int, count:Int):Void
		this.assignBytes(source.rawBytes(), at << 2, count);

	public static function ofBytes(bytes:Bytes, at:Int, count:Int):IntColumn {
		if (at < 0 || count < 0 || at + count * 4 > bytes.length)
			throw new InternalError('An integer column of $count entries from $at is outside its ${bytes.length} bytes');
		var storage = new IntColumnStorage();
		storage.take(bytes, at, count);
		return cast storage;
	}

	public static function of(values:Array<Int>):IntColumn {
		var column = new IntColumn();
		column.resize(values.length);
		for (index in 0...values.length)
			column[index] = values[index];
		return column;
	}
}

private class IntColumnStorage {
	static final EMPTY = Bytes.alloc(0);
	static inline final MAX_ENTRIES = 0x1FFFFFFF;

	var data:Bytes = EMPTY;
	public var length = 0;
	public var capacity = 0;

	public function new() {}

	public inline function get(index:Int):Int {
		if ((cast index:UInt32) >= (cast length:UInt32))
			throw new InternalError('An integer column of $length entries has no entry $index');
		return data.getInt32(index << 2);
	}

	public inline function set(index:Int, value:Int):Int {
		if ((cast index:UInt32) >= (cast length:UInt32))
			lengthen(index);
		data.setInt32(index << 2, value);
		return value;
	}

	public inline function push(value:Int):Int {
		if (length >= capacity)
			grow(length + 1);
		data.setInt32(length << 2, value);
		return ++length;
	}

	public inline function push2(a:Int, b:Int):Void {
		var end = length + 2;
		if (end > capacity)
			grow(end);
		var at = length << 2;
		data.setInt32(at, a);
		data.setInt32(at + 4, b);
		length = end;
	}

	public inline function push3(a:Int, b:Int, c:Int):Void {
		var end = length + 3;
		if (end > capacity)
			grow(end);
		var at = length << 2;
		data.setInt32(at, a);
		data.setInt32(at + 4, b);
		data.setInt32(at + 8, c);
		length = end;
	}

	public inline function push4(a:Int, b:Int, c:Int, d:Int):Void {
		var end = length + 4;
		if (end > capacity)
			grow(end);
		var at = length << 2;
		data.setInt32(at, a);
		data.setInt32(at + 4, b);
		data.setInt32(at + 8, c);
		data.setInt32(at + 12, d);
		length = end;
	}

	public inline function push5(a:Int, b:Int, c:Int, d:Int, e:Int):Void {
		var end = length + 5;
		if (end > capacity)
			grow(end);
		var at = length << 2;
		data.setInt32(at, a);
		data.setInt32(at + 4, b);
		data.setInt32(at + 8, c);
		data.setInt32(at + 12, d);
		data.setInt32(at + 16, e);
		length = end;
	}

	public inline function push6(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int):Void {
		var end = length + 6;
		if (end > capacity)
			grow(end);
		var at = length << 2;
		data.setInt32(at, a);
		data.setInt32(at + 4, b);
		data.setInt32(at + 8, c);
		data.setInt32(at + 12, d);
		data.setInt32(at + 16, e);
		data.setInt32(at + 20, f);
		length = end;
	}

	public function appendFrom(from:IntColumnStorage):Void {
		var count = from.length;
		if (count == 0)
			return;
		var end = length + count;
		if (end > capacity)
			grow(end);
		data.blit(length << 2, from.data, 0, count << 2);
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
			throw new InternalError('An integer column cannot hold $required entries');
		var grown = Bytes.alloc(required << 2);
		var kept = length < required ? length : required;
		if (kept > 0)
			grown.blit(0, data, 0, kept << 2);
		data = grown;
		capacity = required;
	}

	function lengthen(index:Int):Void {
		if (index < 0)
			throw new InternalError('An integer column of $length entries has no entry $index');
		resize(index + 1);
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw new InternalError('An integer column cannot be $required long');
		if (required > length) {
			grow(required);
			for (i in length...required)
				data.setInt32(i << 2, 0);
		}
		length = required;
	}

	public function assign(from:IntColumnStorage):Void {
		grow(from.length);
		if (from.length > 0)
			data.blit(0, from.data, 0, from.length << 2);
		length = from.length;
	}

	public function assignSlice(from:IntColumnStorage, start:Int, count:Int):Void {
		if (count == 0) {
			length = 0;
			return;
		}
		reserve(count);
		data.blit(0, from.data, start << 2, count << 2);
		length = count;
	}

	public function take(bytes:Bytes, at:Int, count:Int):Void {
		reserve(count);
		if (count > 0)
			data.blit(0, bytes, at, count << 2);
		length = count;
	}

	public function writeTo(target:Bytes, at:Int):Void
		if (length > 0)
			target.blit(at, data, 0, length << 2);

	public function assignBytes(source:Bytes, at:Int, count:Int):Void {
		if (count > capacity)
			reserve(count);
		if (count > 0)
			data.blit(0, source, at, count << 2);
		length = count;
	}

	public function writeSliceTo(start:Int, count:Int, target:Bytes, at:Int):Void
		if (count > 0)
			target.blit(at, data, start << 2, count << 2);

	public function copy():IntColumnStorage {
		var result = new IntColumnStorage();
		if (length > 0) {
			result.reserve(length);
			result.data.blit(0, data, 0, length << 2);
			result.length = length;
		}
		return result;
	}

	public function release():Void {
		data = EMPTY;
		length = 0;
		capacity = 0;
	}

	public function splice(start:Int, count:Int):Void {
		if (start < 0 || count < 0 || start + count > length)
			throw new InternalError('An integer column of $length entries has no entries $start...${start + count}');
		data.blit(start << 2, data, (start + count) << 2, (length - start - count) << 2);
		length -= count;
	}

	public function insert(at:Int, value:Int):Void {
		if (at < 0 || at > length)
			throw new InternalError('An integer column of $length entries cannot take an entry at $at');
		grow(length + 1);
		data.blit((at + 1) << 2, data, at << 2, (length - at) << 2);
		data.setInt32(at << 2, value);
		length++;
	}

	public function insert3(at:Int, a:Int, b:Int, c:Int):Void {
		if (at < 0 || at > length)
			throw new InternalError('An integer column of $length entries cannot take 3 entries at $at');
		grow(length + 3);
		if (at < length)
			data.blit((at + 3) << 2, data, at << 2, (length - at) << 2);
		var pos = at << 2;
		data.setInt32(pos, a);
		data.setInt32(pos + 4, b);
		data.setInt32(pos + 8, c);
		length += 3;
	}
}

class IntColumnPacker {
	public function new(totalEntries:Int) {
		if (totalEntries > 0x1FFFFFFF)
			throw new InternalError('Packed integer columns cannot hold $totalEntries entries');
	}

	public function pack(source:IntColumn):IntColumn
		return source.length == 0 ? new IntColumn() : source.copy();
}

class IntColumnIterator {
	final column:IntColumn;
	var index = 0;

	public inline function new(column:IntColumn)
		this.column = column;

	public inline function hasNext():Bool
		return index < column.length;

	public inline function next():Int
		return column[index++];
}
#else
import runtime.memory.CollectedBlocks;
import runtime.memory.RawPtr;
import runtime.memory.Span;

/**
 * A growable column of 32-bit integers in a block of memory the collector owns, which holds no pointers.
 * Used across compiler layers (`TypedBody`, `IrBody`, `HlBody`, etc.): a block is copied, written, and read as it lies.
 *
 * The storage is a span (`runtime.memory.Span`), so a read checks its index against the length and loads in
 * place in one operation, as an array read does (ADR 0029); growing gives the column a larger block.
 */
abstract IntColumn(IntColumnStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new IntColumnStorage();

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

	/** Appends 6 entries in one capacity check. */
	public inline function push6(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int):Void
		this.push6(a, b, c, d, e, f);

	/** Appends all entries of `from` in one block copy. */
	public inline function appendFrom(from:IntColumn):Void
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

	public inline function copy():IntColumn
		return cast this.copy();

	/** Makes the column hold what `from` holds, copying the block. */
	public inline function assign(from:IntColumn):Void
		this.assign(cast from);

	/** Makes the column hold the `count` entries of `from` starting at `start`, copying the slice. */
	public inline function assignSlice(from:IntColumn, start:Int, count:Int):Void
		this.assignSlice(cast from, start, count);

	/**
	 * Empties the column and gives its block back to the collector at once, for the holder of its only reference: no other column
	 * may share the block.
	 */
	public inline function release():Void
		this.release();

	/** Moves the entries out of the heap when a waiting server does so (`ColdArena`): they are read and written there. */
	public inline function keepCold():Void
		this.keepCold();

	/** Removes `count` entries from `start`. */
	public inline function splice(start:Int, count:Int):Void
		this.splice(start, count);

	public inline function insert(at:Int, value:Int):Void
		this.insert(at, value);

	/** Inserts 3 entries at `at` in one shift. */
	public inline function insert3(at:Int, a:Int, b:Int, c:Int):Void
		this.insert3(at, a, b, c);

	public inline function iterator():IntColumnIterator
		return new IntColumnIterator(cast this);

	/** Copies the column's `length` little-endian 32-bit integers into `target` from byte `at`. */
	public inline function writeTo(target:std.bytes.Bytes, at:Int):Void
		this.writeTo(target, at);

	/** Copies `count` little-endian 32-bit integers starting at `start` into `target` from byte `at`. */
	public inline function writeSliceTo(start:Int, count:Int, target:std.bytes.Bytes, at:Int):Void
		this.writeSliceTo(start, count, target, at);

	/** Copies the column's entries to `target` from entry `at`, which must have room for them: a block of another layout. */
	public inline function writeToRaw(target:RawPtr<Int>, at:Int):Void
		this.writeToRaw(target, at);

	/** Makes the column hold the `count` entries of `source` from entry `at`, copying them. */
	public inline function assignRaw(source:RawPtr<Int>, at:Int, count:Int):Void
		this.assignRaw(source, at, count);

	/** Copies the column's entries to `target` from entry `at`, which must have room for them. */
	public inline function writeToSlab(target:AtomicSlab, at:Int):Void
		this.writeToRaw(target.asInts(), at);

	/** Makes the column hold the `count` entries of `source` from entry `at`, copying them. */
	public inline function assignSlab(source:AtomicSlab, at:Int, count:Int):Void
		this.assignRaw(source.asInts(), at, count);

	/**
	 * A column of the `count` little-endian 32-bit integers of `bytes` from byte `at`, which must hold them: a stored column
	 * read as it lies, in one copy.
	 */
	public static function ofBytes(bytes:std.bytes.Bytes, at:Int, count:Int):IntColumn {
		if (at < 0 || count < 0 || at + count * 4 > bytes.length)
			throw new InternalError('An integer column of $count entries from $at is outside its ${bytes.length} bytes');
		var storage = new IntColumnStorage();
		storage.take(bytes, at, count);
		return cast storage;
	}

	/** A column holding `values`. */
	public static function of(values:Array<Int>):IntColumn {
		var column = new IntColumn();
		column.resize(values.length);
		for (index in 0...values.length)
			column[index] = values[index];
		return column;
	}
}

/** What an `IntColumn` is: a span over a block of its own, which `owner` and `base` both start. */
private class IntColumnStorage extends Span<Int> {
	public var capacity = 0;

	/** The most entries a block holds: its size in bytes is an Int. */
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

	public inline function push2(a:Int, b:Int):Void {
		var end = length + 2;
		if (end > capacity)
			grow(end);
		unsafe {
			var p = base.offset(length);
			p.store(a);
			p.offset(1).store(b);
		}
		length = end;
	}

	public inline function push3(a:Int, b:Int, c:Int):Void {
		var end = length + 3;
		if (end > capacity)
			grow(end);
		unsafe {
			var p = base.offset(length);
			p.store(a);
			p.offset(1).store(b);
			p.offset(2).store(c);
		}
		length = end;
	}

	public inline function push4(a:Int, b:Int, c:Int, d:Int):Void {
		var end = length + 4;
		if (end > capacity)
			grow(end);
		unsafe {
			var p = base.offset(length);
			p.store(a);
			p.offset(1).store(b);
			p.offset(2).store(c);
			p.offset(3).store(d);
		}
		length = end;
	}

	public inline function push5(a:Int, b:Int, c:Int, d:Int, e:Int):Void {
		var end = length + 5;
		if (end > capacity)
			grow(end);
		unsafe {
			var p = base.offset(length);
			p.store(a);
			p.offset(1).store(b);
			p.offset(2).store(c);
			p.offset(3).store(d);
			p.offset(4).store(e);
		}
		length = end;
	}

	public inline function push6(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int):Void {
		var end = length + 6;
		if (end > capacity)
			grow(end);
		unsafe {
			var p = base.offset(length);
			p.store(a);
			p.offset(1).store(b);
			p.offset(2).store(c);
			p.offset(3).store(d);
			p.offset(4).store(e);
			p.offset(5).store(f);
		}
		length = end;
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
			throw new InternalError('An integer column cannot hold $required entries');
		unsafe {
			var grown:RawPtr<Int> = CollectedBlocks.allocate(required * 4).castTo(), old = base;
			// A column over another's block has no room of its own, whatever its length.
			var kept = length < required ? length : required;
			if (kept > 0)
				CollectedBlocks.copy(grown, 0, base, 0, kept * 4);
			base = grown;
			owner = grown.castTo();
			// A block the column made (it had room) is its alone, as `release` says: it goes back now, not at the next collection.
			if (capacity > 0)
				CollectedBlocks.free(old);
		}
		capacity = required;
	}

	/** Lengthens the column to hold entry `index`, the new entries 0. */
	function lengthen(index:Int):Void {
		if (index < 0)
			throw new InternalError('An integer column of $length entries has no entry $index');
		resize(index + 1);
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw new InternalError('An integer column cannot be $required long');
		if (required > length) {
			grow(required);
			unsafe {
				CollectedBlocks.fill(base, length * 4, (required - length) * 4, 0);
			}
		}
		length = required;
	}

	public function assign(from:IntColumnStorage):Void {
		grow(from.length);
		if (from.length > 0)
			unsafe {
				CollectedBlocks.copy(base, 0, from.base, 0, from.length * 4);
			}
		length = from.length;
	}

	public function assignSlice(from:IntColumnStorage, start:Int, count:Int):Void {
		if (count == 0) {
			length = 0;
			return;
		}
		reserve(count);
		unsafe {
			CollectedBlocks.copy(base, 0, from.base, start * 4, count * 4);
		}
		length = count;
	}

	/** Holds the `count` entries of `bytes` from byte `at`, in a block of their size. */
	public function take(bytes:std.bytes.Bytes, at:Int, count:Int):Void {
		reserve(count);
		if (count > 0)
			unsafe {
				CollectedBlocks.copy(base, 0, (cast bytes.getData():RawPtr<Int>), at, count * 4);
			}
		length = count;
	}

	/** Copies the column's entries into `target` from byte `at`. */
	public function writeTo(target:std.bytes.Bytes, at:Int):Void
		if (length > 0)
			unsafe {
				CollectedBlocks.copy((cast target.getData():RawPtr<Int>), at, base, 0, length * 4);
			}

	public function writeToRaw(target:RawPtr<Int>, at:Int):Void
		if (length > 0)
			unsafe {
				CollectedBlocks.copy(target, at * 4, base, 0, length * 4);
			}

	public function assignRaw(source:RawPtr<Int>, at:Int, count:Int):Void {
		if (count > capacity)
			reserve(count);
		if (count > 0)
			unsafe {
				CollectedBlocks.copy(base, 0, source, at * 4, count * 4);
			}
		length = count;
	}

	/** Copies `count` entries starting at `start` into `target` from byte `at`. */
	public function writeSliceTo(start:Int, count:Int, target:std.bytes.Bytes, at:Int):Void
		if (count > 0)
			unsafe {
				CollectedBlocks.copy((cast target.getData():RawPtr<Int>), at, base, start * 4, count * 4);
			}

	public function copy():IntColumnStorage {
		var result = new IntColumnStorage();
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

	public function keepCold():Void {
		#if !wasm
		var arena = ColdArena.active();
		if (arena == null || length == 0 || runtime.StoreNatives.holds(base))
			return;
		var at = arena.place(length * 4), chunk = arena.chunk;
		if (at < 0 || chunk == null)
			return;
		unsafe {
			var to:RawPtr<Int> = AtomicSlab.ofBytes(chunk).asBytes().offset(at).castTo(), old = base;
			CollectedBlocks.copy(to, 0, old, 0, length * 4);
			base = to;
			owner = runtime.StoreNatives.owner(chunk);
			if (capacity > 0)
				CollectedBlocks.free(old);
		}
		// None is its own, so one more entry moves the column back.
		capacity = 0;
		#end
	}

	public function splice(start:Int, count:Int):Void {
		if (start < 0 || count < 0 || start + count > length)
			throw new InternalError('An integer column of $length entries has no entries $start...${start + count}');
		unsafe {
			CollectedBlocks.copy(base, start * 4, base, (start + count) * 4, (length - start - count) * 4);
		}
		length -= count;
	}

	public function insert(at:Int, value:Int):Void {
		if (at < 0 || at > length)
			throw new InternalError('An integer column of $length entries cannot take an entry at $at');
		grow(length + 1);
		unsafe {
			CollectedBlocks.copy(base, (at + 1) * 4, base, at * 4, (length - at) * 4);
			base.offset(at).store(value);
		}
		length++;
	}

	public function insert3(at:Int, a:Int, b:Int, c:Int):Void {
		if (at < 0 || at > length)
			throw new InternalError('An integer column of $length entries cannot take 3 entries at $at');
		grow(length + 3);
		unsafe {
			if (at < length)
				CollectedBlocks.copy(base, (at + 3) * 4, base, at * 4, (length - at) * 4);
			var p = base.offset(at);
			p.store(a);
			p.offset(1).store(b);
			p.offset(2).store(c);
		}
		length += 3;
	}

	/** A slice of `slab` starting at `offset` entries with `count` entries copied from `source` (`capacity = 0`, owned by `slab`). */
	public static function sliceFrom(slab:RawPtr<Int>, offset:Int, source:IntColumnStorage):IntColumnStorage {
		var result = new IntColumnStorage();
		var count = source.length;
		unsafe {
			result.owner = slab.castTo();
			result.base = slab.offset(offset);
			result.length = count;
			if (count > 0)
				CollectedBlocks.copy(result.base, 0, source.base, 0, count * 4);
		}
		return result;
	}
}

/**
 * Packs a group of `IntColumn`s into one contiguous pointer-free collector block (`Span` slices sharing one `owner`),
 * eliminating per-column allocation overhead and GC size-class fragmentation.
 */
class IntColumnPacker {
	var slab:RawPtr<Int>;
	var cursor = 0;

	public function new(totalEntries:Int) {
		if (totalEntries > 0x1FFFFFFF)
			throw new InternalError('Packed integer columns cannot hold $totalEntries entries');
		slab = totalEntries > 0 ? unsafe {
			CollectedBlocks.allocate(totalEntries * 4).castTo()
		} : RawPtr.nullPtr();
	}

	public function pack(source:IntColumn):IntColumn {
		var storage:IntColumnStorage = cast source;
		var count = storage.length;
		if (count == 0)
			return new IntColumn();
		var offset = cursor;
		cursor += count;
		return cast IntColumnStorage.sliceFrom(slab, offset, storage);
	}
}

/** The entries of an `IntColumn`, in order. */
class IntColumnIterator {
	final column:IntColumn;
	var index = 0;

	public inline function new(column:IntColumn)
		this.column = column;

	public inline function hasNext():Bool
		return index < column.length;

	public inline function next():Int
		return column[index++];
}
#end

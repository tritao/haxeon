package compiler.query;

import compiler.core.InternalError;
#if haxeon
import compiler.core.AtomicSlab;
import runtime.memory.RawPtr;
#end

/**
 * A growable column of `Int`s a session keeps from one build to the next (a memo's revisions, the slot of a key, the version a value
 * was made from), used as an `Array<Int>` is. While a build makes it, each entry takes 4 bytes. Between builds `narrow` holds it at
 * its length in the fewest bytes its values fit, 1 to 4 each, where it is read and written in place: an edit's build touches a
 * few entries of each column, so nothing is unpacked for it. A write that does not fit makes the column wide again.
 *
 * Narrow, an entry is 0 for the value 0 (no revision, no slot) and else the value's distance from `base`, which `narrow` puts below
 * the least value, as revisions and versions only grow. Only one thread at a time uses a column, as the kinds that hold them.
 *
 * On stock Haxe it is the array, never narrowed.
 */
abstract NarrowColumn(NarrowColumnStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new NarrowColumnStorage();

	inline function get_length():Int
		return this.length;

	@:arrayAccess
	public inline function get(index:Int):Int
		return this.get(index);

	/** Sets entry `index`; one past the end lengthens the column, the entries between made 0. */
	@:arrayAccess
	public inline function set(index:Int, value:Int):Int {
		this.set(index, value);
		return value;
	}

	public inline function push(value:Int):Void
		this.push(value);

	/** Makes the column `length` long; new entries are 0. */
	public inline function resize(length:Int):Void
		this.resize(length);

	/** Makes room for `length` entries. */
	public inline function reserve(length:Int):Void
		this.reserve(length);

	/** Puts `value` before entry `at`. */
	public function insert(at:Int, value:Int):Void {
		var index = this.length;
		push(value);
		while (index > at) {
			set(index, get(index - 1));
			index--;
		}
		set(at, value);
	}

	/** Takes entry `at` out. */
	public function removeAt(at:Int):Void {
		var last = this.length - 1;
		for (index in at...last)
			set(index, get(index + 1));
		this.resize(last);
	}

	/** Lengthens the column to `length`, or leaves one as long. */
	public inline function extend(length:Int):Void
		if (length > this.length)
			this.resize(length);

	public inline function iterator():NarrowColumnIterator
		return new NarrowColumnIterator(cast this);

	/** Holds the column in as few bytes as its values fit, with room for the few entries an edit adds; between builds. A small one stays as it is. */
	public inline function narrow():Void
		this.narrow(0);

	/**
	 * `narrow`, leaving room for values up to `most`, larger than those held, which the next build may set: without it each edit would
	 * make the column wide.
	 */
	public inline function narrowTo(most:Int):Void
		this.narrow(most);

	/** Leaves a column every build adds to at 4 bytes an entry, with room for an eighth more: narrow, each would copy it to grow. */
	public inline function settle():Void
		this.settle();

	/** How many bytes the entries take. */
	public inline function bytes():Int
		return this.bytes();

	/** A column holding the first `count` of `values`. */
	public static function of(values:Array<Int>, count:Int):NarrowColumn {
		var column = new NarrowColumn();
		column.resize(count);
		for (index in 0...count)
			column[index] = values[index];
		return column;
	}
}

class NarrowColumnIterator {
	final column:NarrowColumn;
	var index = 0;

	public inline function new(column:NarrowColumn)
		this.column = column;

	public inline function hasNext():Bool
		return index < column.length;

	public inline function next():Int
		return column[index++];
}

#if haxeon
private class NarrowColumnStorage {
	/** Columns shorter than this are not worth narrowing. */
	static inline final LEAST = 48;

	/** The codes a width of 1 and of 2 bytes holds: `narrow` leaves room above the values for those of the builds to come. */
	static inline final BYTE_CODES = 256;

	static inline final HALF_CODES = 65536;

	/** Those a width of 3 holds. */
	static inline final MOST_CODES = 0x1000000;

	public var length = 0;

	var block:AtomicSlab;
	var capacity = 0;

	/** Bytes an entry takes, 1 to 4, and the bits those are of the 4 a read loads. */
	var width = 4;

	var mask = -1;

	/** What a code other than 0 is added to; 0 for a width of 4, whose codes are the values. */
	var base = 0;

	/** The length at which `narrow` last found that the values need 4 bytes each: it looks again once the column has grown. */
	var wideAt = -1;

	public function new()
		block = AtomicSlab.nullSlab();

	/**
	 * Not inline, as `push`: the kinds are generic, and each of their many copies held this code at every read, which cost each
	 * process that loads the compiler 3 MB, whether it builds or not. A call costs an edit nothing that could be measured.
	 */
	public function get(index:Int):Int {
		if ((cast index:UInt32) >= (cast length:UInt32))
			throw outside(index);
		return valueAt(index);
	}

	/** One load whatever the width, as reads are most of what a build does with a column; `alloc` leaves the bytes past the last. */
	inline function valueAt(index:Int):Int {
		var bytes:RawPtr<UInt8> = block,
			entry:RawPtr<Int> = bytes.offset(index * width).castTo(),
			code = entry.load() & mask;
		return code == 0 ? 0 : base + code;
	}

	/** A block of `entries` entries of `width` bytes, with the bytes a read of the last one loads past it. */
	static inline function alloc(entries:Int, width:Int):AtomicSlab
		return AtomicSlab.alloc(entries * width + 4 - width);

	inline function setCode(index:Int, code:Int):Void
		if (width == 1)
			block.setByte(index, code);
		else if (width == 2)
			halves(block).offset(index).store(cast code);
		else {
			var at = index * 3;
			block.setByte(at, code & 0xFF);
			block.setByte(at + 1, code >> 8 & 0xFF);
			block.setByte(at + 2, code >> 16 & 0xFF);
		}

	static inline function halves(block:AtomicSlab):RawPtr<UInt16> {
		var bytes:RawPtr<UInt8> = block;
		return bytes.castTo();
	}

	public inline function set(index:Int, value:Int):Void
		if (width == 4 && (cast index:UInt32) < (cast length:UInt32))
			block.setInt(index, value);
		else
			setSlow(index, value);

	public function push(value:Int):Void
		if (width == 4 && length < capacity)
			block.setInt(length++, value);
		else
			setSlow(length, value);

	function setSlow(index:Int, value:Int):Void {
		if (index >= length) {
			if (index >= capacity)
				reserve(index + 1 + (width == 4 ? index >> 1 : index >> 4));
			if (index > length)
				resize(index);
			length = index + 1;
		} else if (index < 0)
			throw outside(index);
		if (width != 4) {
			var code = value == 0 ? 0 : value - base;
			// A distance that wrapped is out of range either way.
			if (value == 0 || code > 0 && code < (1 << width * 8)) {
				setCode(index, code);
				return;
			}
			widen();
		}
		block.setInt(index, value);
	}

	/** Gives the column room for `required` entries. */
	public function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (required < 4)
			required = 4;
		var grown = alloc(required, width), old = block;
		if (length > 0)
			grown.copyFrom(0, old, 0, length * width);
		block = grown;
		capacity = required;
		if (!old.isNull())
			old.free();
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw outside(required);
		if (required > length) {
			reserve(required);
			block.fillBytes(length * width, (required - length) * width, 0);
		}
		length = required;
	}

	function widen():Void {
		var wide = alloc(capacity, 4), old = block;
		for (index in 0...length)
			wide.setInt(index, valueAt(index));
		block = wide;
		width = 4;
		mask = -1;
		base = 0;
		wideAt = -1;
		old.free();
	}

	public function narrow(expected:Int):Void {
		if (width != 4 || length < LEAST || length == wideAt)
			return;
		var least = 0, most = 0, some = false, block = this.block;
		for (index in 0...length) {
			var value = block.getInt(index);
			if (value == 0)
				continue;
			if (!some) {
				least = value;
				most = value;
				some = true;
			} else if (value < least)
				least = value;
			else if (value > most)
				most = value;
		}
		if (expected > most)
			most = expected;
		// Room below for the -1 of a slot given back, where the values start about there anyway.
		var from = least < 3 && least > -2 ? -2 : least - 1,
			codes = most - from;
		if (codes < 0 || least < -0x40000000 || codes >= MOST_CODES - (MOST_CODES >> 3)) {
			wideAt = length;
			trim(0);
			return;
		}
		var narrower = codes < BYTE_CODES >> 1 ? 1 : codes < HALF_CODES - (HALF_CODES >> 3) ? 2 : 3,
			room = length + (length >> 6) + 8,
			made = alloc(room, narrower);
		width = narrower;
		mask = (1 << narrower * 8) - 1;
		base = from;
		this.block = made;
		capacity = room;
		for (index in 0...length) {
			var value = block.getInt(index);
			setCode(index, value == 0 ? 0 : value - from);
		}
		block.free();
	}

	public function settle():Void
		if (width == 4)
			trim(length >> 3);

	/** Gives back the room of a column that stays wide past `room` more entries, when it is more than an eighth. */
	function trim(room:Int):Void {
		if (capacity - length - room <= length >> 3)
			return;
		var exact = alloc(length + room, 4), old = block;
		exact.copyFrom(0, old, 0, length * 4);
		block = exact;
		capacity = length + room;
		old.free();
	}

	public function bytes():Int
		return capacity * width;

	function outside(index:Int):InternalError
		return new InternalError('A column of $length entries has no entry $index');
}
#else
private class NarrowColumnStorage {
	final values:Array<Int> = [];

	public var length(get, never):Int;

	public function new() {}

	inline function get_length():Int
		return values.length;

	public inline function get(index:Int):Int
		return values[index];

	public function set(index:Int, value:Int):Void {
		if (index > values.length)
			resize(index);
		values[index] = value;
	}

	public inline function push(value:Int):Void
		values.push(value);

	/** Not `Array.resize` alone: the Haxe interpreter fills what it adds with null. */
	public function resize(required:Int):Void {
		var from = values.length;
		values.resize(required);
		for (index in from...required)
			values[index] = 0;
	}

	public inline function reserve(required:Int):Void {}

	public function narrow(expected:Int):Void {}

	public function settle():Void {}

	public function bytes():Int
		return values.length * 4;
}
#end

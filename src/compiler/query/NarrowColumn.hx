package compiler.query;

import compiler.core.AtomicSlab;
import compiler.core.ColdArena;
import compiler.core.InternalError;

/**
 * A growable column of `Int`s a session keeps from one build to the next (a memo's revisions, the slot of a key, the version a value
 * was made from), used as an `Array<Int>` is. While a build makes it, each entry takes 4 bytes. Between builds `narrow` holds it at
 * its length in the fewest bytes its values fit, 1 to 4 each, where it is read and written in place: an edit's build touches a
 * few entries of each column, so nothing is unpacked for it. A write that does not fit makes the column wide again.
 *
 * Narrow, an entry is 0 for the value 0 (no revision, no slot) and else the value's distance from `base`, which `narrow` puts below
 * the least value, as revisions and versions only grow. Only one thread at a time uses a column, as the kinds that hold them.
 *
 * Neighbours mostly hold about the same value (what one build made has its revision, slots count up), so a column whose runs of 64
 * entries fit fewer bytes each on its own is held so: each run has a base and a width of its own, and one whose entries are all the same
 * has no bytes besides. A write that does not fit its run encodes that run again, at the end of the block.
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

	/**
	 * The first index from `from` on at which `used` is not 0 and this column, as long as `used` or longer, holds less than
	 * `limit`; -1 for none. One loop over both, for a scan of columns by entry that finds few: `get` is a call for each.
	 * Runs of one value that cannot match are passed over whole. `from` must not be negative.
	 */
	public inline function nextUsedBelow(used:NarrowColumn, limit:Int, from:Int):Int
		return this.nextUsedBelow(used.storage(), limit, from);

	/** `nextUsedBelow`, of the indices at which this column is not 0 either. */
	public inline function nextUsedSet(used:NarrowColumn, from:Int):Int
		return this.nextUsedSet(used.storage(), from);

	inline function storage():NarrowColumnStorage
		return this;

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

	/** `narrow` for a column every build adds to: with room for an eighth more, so that few builds copy it to grow. */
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

private class NarrowColumnStorage {
	/** Columns shorter than this are not worth narrowing. */
	static inline final LEAST = 48;

	/** The room up to which a column that lengthens doubles it (`grow`). */
	static inline final DOUBLED = 4096;

	/** The codes a width of 1 and of 2 bytes holds: `narrow` leaves room above the values for those of the builds to come. */
	static inline final BYTE_CODES = 256;

	static inline final HALF_CODES = 65536;

	/** Those a width of 3 holds. */
	static inline final MOST_CODES = 0x1000000;

	public var length = 0;

	var block:AtomicSlab;

	/** What holds `block` when it lies in a waiting server's files (`ColdArena`), where it is read and written as in the heap. */
	var cold:Null<std.bytes.Bytes> = null;

	var capacity = 0;

	/** Bytes an entry takes, 1 to 4, and the bits those are of the 4 a read loads. */
	var width = 4;

	var mask = -1;

	/** What a code other than 0 is added to; 0 for a width of 4, whose codes are the values. */
	var base = 0;

	/** Whether the entries are in runs (`RUN`), each with a head of its own at the start of `block`; `width` is 0 then. */
	var inRuns = false;

	/** In runs, the bytes of `block` used and those it has: a run encoded again goes to the end. */
	var used = 0;

	var size = 0;

	static inline final RUN_SHIFT = 5;
	static inline final RUN = 1 << RUN_SHIFT;

	/** A run's head: its base, then where its codes start, in bytes, over the bytes each takes (0 when every entry is the base). */
	static inline final HEAD_SHIFT = 3;

	static inline final PLACE_SHIFT = 3;
	static inline final PLACE_WIDTH = 7;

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
		return heldAt(index);
	}

	public function nextUsedBelow(used:NarrowColumnStorage, limit:Int, from:Int):Int {
		var count = scanEnd(used, from);
		if (!inRuns && !used.inRuns) {
			for (index in from...count)
				if (used.valueAt(index) != 0 && valueAt(index) < limit)
					return index;
			return -1;
		}
		var index = from;
		while (index < count) {
			var end = runEnd(index, count);
			if (!used.zeroRun(index) && !(uniformRun(index) && runBase(index) >= limit))
				for (at in index...end)
					if (used.heldAt(at) != 0 && heldAt(at) < limit)
						return at;
			index = end;
		}
		return -1;
	}

	public function nextUsedSet(used:NarrowColumnStorage, from:Int):Int {
		var count = scanEnd(used, from);
		if (!inRuns && !used.inRuns) {
			for (index in from...count)
				if (used.valueAt(index) != 0 && valueAt(index) != 0)
					return index;
			return -1;
		}
		var index = from;
		while (index < count) {
			var end = runEnd(index, count);
			if (!used.zeroRun(index) && !zeroRun(index))
				for (at in index...end)
					if (used.heldAt(at) != 0 && heldAt(at) != 0)
						return at;
			index = end;
		}
		return -1;
	}

	/** Where a scan by `used` from `from` ends; this column must reach as far, as the reads of a scan are not checked. */
	inline function scanEnd(used:NarrowColumnStorage, from:Int):Int {
		var count = used.length;
		if (count > length)
			throw outside(count - 1);
		if (from < 0)
			throw outside(from);
		return count;
	}

	/** Where the run holding `index` ends, at `count` at most; either column of a scan may be the one in runs. */
	static inline function runEnd(index:Int, count:Int):Int {
		var end = (index | RUN - 1) + 1;
		return end < count ? end : count;
	}

	/** Whether `index` lies in a run whose entries are all `runBase`, which its head alone tells. */
	inline function uniformRun(index:Int):Bool
		return inRuns && block.getInt((index >> RUN_SHIFT << 1) + 1) & PLACE_WIDTH == 0;

	/** The base of the run holding `index`, of a column in runs. */
	inline function runBase(index:Int):Int
		return block.getInt(index >> RUN_SHIFT << 1);

	/** Whether a scan can pass over the run holding `index` as all 0; false for one whose codes would have to be read. */
	inline function zeroRun(index:Int):Bool
		return uniformRun(index) && runBase(index) == 0;

	/** `get` without the bounds check. */
	inline function heldAt(index:Int):Int
		return inRuns ? runValueAt(index) : valueAt(index);

	inline function runValueAt(index:Int):Int {
		var head = index >> RUN_SHIFT << 1,
			from = block.getInt(head),
			place = block.getInt(head + 1),
			width = place & PLACE_WIDTH;
		if (width == 0)
			return from;
		var code = block.getIntAtByte((place >> PLACE_SHIFT) + (index & RUN - 1) * width)
			& (-1 >>> (32 - (width << 3)));
		return code == 0 ? 0 : from + code;
	}

	/** One load whatever the width, as reads are most of what a build does with a column; `alloc` leaves the bytes past the last. */
	inline function valueAt(index:Int):Int {
		var code = block.getIntAtByte(index * width) & mask;
		return code == 0 ? 0 : base + code;
	}

	/** A block of `entries` entries of `width` bytes, with the bytes a read of the last one loads past it. */
	static inline function alloc(entries:Int, width:Int):AtomicSlab
		return AtomicSlab.alloc(entries * width + 4 - width);

	inline function setCode(index:Int, code:Int):Void
		if (width == 1)
			block.setByte(index, code);
		else if (width == 2)
			block.setUInt16(index, code);
		else {
			var at = index * 3;
			block.setByte(at, code & 0xFF);
			block.setByte(at + 1, code >> 8 & 0xFF);
			block.setByte(at + 2, code >> 16 & 0xFF);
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
				grow(index + 1 + (width == 4 ? index >> 1 : index >> 4));
			if (index > length)
				resize(index);
			length = index + 1;
		} else if (index < 0)
			throw outside(index);
		if (inRuns && setInRun(index, value))
			return;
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

	/** Sets an entry of a column in runs; false when the column is wide now instead, as its runs would take as much. */
	function setInRun(index:Int, value:Int):Bool {
		var head = index >> RUN_SHIFT << 1,
			from = block.getInt(head),
			place = block.getInt(head + 1),
			width = place & PLACE_WIDTH;
		if (width == 0) {
			if (value == from)
				return true;
		} else {
			var code = value == 0 ? 0 : value - from;
			if (width == 4 || value == 0 || code > 0 && code < (1 << (width << 3))) {
				storeCode(block, (place >> PLACE_SHIFT) + (index & RUN - 1) * width, width, code);
				return true;
			}
		}
		// The run again, with the new value, and room above it for the revisions of the builds to come.
		var first = index & ~(RUN - 1), least = value, most = value;
		for (at in first...first + RUN) {
			var held = at == index ? value : runValueAt(at);
			if (held == 0)
				continue;
			if (least == 0 || held < least)
				least = held;
			if (most == 0 || held > most)
				most = held;
		}
		// A run being appended to takes whole values: most of those to come would otherwise encode it again.
		var made = index == length - 1 && width == 0 && from == 0 ? 4 : widthOf(least, most),
			room = made << RUN_SHIFT,
			// No wider than before it fits where it is: an entry is written once those from it on are all that is still to read.
			again = made <= width;
		if (!again && used + room + 4 > size) {
			var larger = size + (size >> 1) + (RUN << 3);
			if (larger > (capacity << 1) + capacity) {
				widen();
				return false;
			}
			var grown = AtomicSlab.alloc(larger), old = block;
			grown.copyFrom(0, old, 0, used);
			block = grown;
			size = larger;
			letGo(old);
		}
		var to = again ? place >> PLACE_SHIFT : used, base = made == 4 ? 0 : least - 1;
		for (at in first...first + RUN) {
			var held = at == index ? value : runValueAt(at);
			storeCode(block, to + (at - first) * made, made, held == 0 ? 0 : held - base);
		}
		if (!again)
			used += room;
		block.setInt(head, base);
		block.setInt(head + 1, to << PLACE_SHIFT | made);
		return true;
	}

	/** The bytes a code takes in a run whose values other than 0 are from `least` to `most`, a quarter of a byte's codes left free. */
	static function widthOf(least:Int, most:Int):Int {
		var codes = most - least + 1;
		return codes < 0 ? 4 : codes < BYTE_CODES - (BYTE_CODES >> 2) ? 1 : codes < HALF_CODES - (HALF_CODES >> 3) ? 2
			: codes < MOST_CODES - (MOST_CODES >> 3) ? 3 : 4;
	}

	static inline function storeCode(block:AtomicSlab, at:Int, width:Int, code:Int):Void {
		block.setByte(at, code & 0xFF);
		if (width > 1)
			block.setByte(at + 1, code >> 8 & 0xFF);
		if (width > 2)
			block.setByte(at + 2, code >> 16 & 0xFF);
		if (width > 3)
			block.setByte(at + 3, code >>> 24);
	}

	/**
	 * Holds a wide column's `length` entries in runs when that takes under half of `plain` bytes: a column in runs costs more to
	 * write. The entries of the last run past `length`, and of the runs `room` adds, read as 0.
	 */
	function toRuns(plain:Int, room:Int):Bool {
		var wide = block,
			runs = room + RUN - 1 >> RUN_SHIFT,
			most = plain >> 1;
		inline function held(index:Int):Int
			return index < length ? wide.getInt(index) : 0;
		// Twice over the runs: what they take, then their codes.
		var made = AtomicSlab.nullSlab(), measured = 0;
		for (pass in 0...2) {
			var at = runs << HEAD_SHIFT;
			for (run in 0...runs) {
				var first = run << RUN_SHIFT, value = held(first), same = true, least = value, top = value;
				if (first >= length)
					value = 0;
				else
					for (index in first + 1...first + RUN) {
						var other = held(index);
						if (other != value)
							same = false;
						if (other != 0) {
							if (least == 0 || other < least)
								least = other;
							if (top == 0 || other > top)
								top = other;
						}
					}
				var width = same ? 0 : widthOf(least, top);
				if (pass == 1) {
					var from = same ? value : width == 4 ? 0 : least - 1;
					made.setInt(run << 1, from);
					made.setInt((run << 1) + 1, at << PLACE_SHIFT | width);
					if (width != 0)
						for (index in first...first + RUN) {
							var other = held(index);
							storeCode(made, at + (index - first) * width, width, other == 0 ? 0 : other - from);
						}
				}
				at += width << RUN_SHIFT;
				if (at > most)
					return false;
			}
			if (pass == 0) {
				measured = at;
				size = at + (at >> 4) + (RUN << 4) + 4;
				made = AtomicSlab.alloc(size);
			}
		}
		block = made;
		used = measured;
		inRuns = true;
		width = 0;
		capacity = runs << RUN_SHIFT;
		letGo(wide);
		return true;
	}

	/**
	 * Room for `required` entries in a column that lengthens as a build goes. A short one at least doubles, as each step allocates a
	 * copy; past `DOUBLED` entries what is left unused costs more than the steps, and the caller says how much it wants.
	 */
	inline function grow(required:Int):Void
		if (required > capacity)
			reserve(width == 4 && capacity <= DOUBLED && required < capacity << 1 ? capacity << 1 : required);

	/** Gives the column room for `required` entries, and no more. */
	public function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (inRuns) {
			widen(required);
			return;
		}
		if (required < 4)
			required = 4;
		var grown = alloc(required, width), old = block;
		if (length > 0)
			grown.copyFrom(0, old, 0, length * width);
		block = grown;
		capacity = required;
		letGo(old);
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw outside(required);
		if (required > length) {
			grow(required);
			if (inRuns) {
				// What a longer column held there is still in the runs.
				var from = length;
				length = required;
				for (index in from...required)
					if (runValueAt(index) != 0)
						setSlow(index, 0);
				return;
			}
			block.fillBytes(length * width, (required - length) * width, 0);
		}
		length = required;
	}

	/** Holds the values themselves, with room for `room` entries when that is more than there is. */
	function widen(room:Int = 0):Void {
		if (room < capacity)
			room = capacity;
		var wide = alloc(room, 4), old = block;
		for (index in 0...length)
			wide.setInt(index, inRuns ? runValueAt(index) : valueAt(index));
		block = wide;
		capacity = room;
		inRuns = false;
		width = 4;
		mask = -1;
		base = 0;
		wideAt = -1;
		letGo(old);
	}

	/** Gives back `old`, the block another took the place of. */
	inline function letGo(old:AtomicSlab):Void
		if (cold != null)
			cold = null;
		else if (!old.isNull())
			old.free();

	/** Moves the block out of the heap when a waiting server does so (`ColdArena`), with the room it has. */
	function keepCold():Void {
		var arena = ColdArena.active();
		if (arena == null || cold != null || block.isNull())
			return;
		var held = inRuns ? size : capacity * width + 4 - width,
			at = arena.place(held),
			chunk = arena.chunk;
		if (at < 0 || chunk == null)
			return;
		var to = AtomicSlab.ofBytesAt(chunk, at), old = block;
		to.copyFrom(0, old, 0, held);
		block = to;
		old.free();
		cold = chunk;
	}

	public function narrow(expected:Int):Void {
		narrowBlock(expected);
		keepCold();
	}

	function narrowBlock(expected:Int):Void {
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
			room = length + (length >> 6) + 8;
		// A run with no entries yet is a head alone, so runs leave more room than a width does.
		if (length >= RUN << 1 && toRuns(room * narrower, length + (length >> 3) + 8))
			return;
		var made = alloc(room, narrower);
		width = narrower;
		mask = (1 << narrower * 8) - 1;
		base = from;
		this.block = made;
		capacity = room;
		for (index in 0...length) {
			var value = block.getInt(index);
			setCode(index, value == 0 ? 0 : value - from);
		}
		letGo(block);
	}

	public function settle():Void {
		if (width == 4)
			trim(length >> 3);
		keepCold();
	}

	/** Gives back the room of a column that stays wide past `room` more entries, when it is more than an eighth. */
	function trim(room:Int):Void {
		if (capacity - length - room <= length >> 3)
			return;
		var exact = alloc(length + room, 4), old = block;
		exact.copyFrom(0, old, 0, length * 4);
		block = exact;
		capacity = length + room;
		letGo(old);
	}

	public function bytes():Int
		return inRuns ? size : capacity * width;

	function outside(index:Int):InternalError
		return new InternalError('A column of $length entries has no entry $index');
}

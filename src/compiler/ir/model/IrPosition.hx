package compiler.ir.model;

import compiler.core.InternalError;
import compiler.ir.model.SourceProvenance.SourceLocation;
import compiler.ir.model.SourceProvenance.SourceOrigin;
import sys.thread.Mutex;

/**
 * Where an IR row comes from (`SourceProvenance`), interned for the process like `IrSymbol` and `IrTypeIds`: equal positions get
 * one id, so a body holds one integer per row, copying a row to another body copies the integer, and two rows' positions
 * compare as two integers. A position is a location relative to its anchor (`SourceLocation`) and whether, and why, the compiler
 * generated the row; locations relative to anchors stay the same when text above their declaration moves, so an edit interns
 * new positions only where the edited declaration changed. Ids are given in the order the process first sees positions, so
 * they may index tables but must never decide the order of anything a compile writes. The table only grows.
 */
@:nullSafety(Strict)
abstract IrPosition(Int) {
	inline function new(id:Int)
		this = id;

	public inline function toInt():Int
		return this;

	/** The position with id `id`, which must be one this table gave. */
	public static inline function ofInt(id:Int):IrPosition
		return new IrPosition(id);

	/** The position of `provenance`, kept on it once interned. */
	public static function of(provenance:SourceProvenance):IrPosition {
		var known = provenance.positionId;
		if (known >= 0)
			return new IrPosition(known);
		var location = provenance.location,
			flags = switch provenance.origin {
				case UserSource: 0;
				case CompilerGenerated(reason): IrPositionTable.GENERATED | IrSymbol.of(reason).id
					<< IrPositionTable.REASON_SHIFT;
			};
		var id = location == null ? IrPositionTable.intern(0, 0, 0, 0, 0, 0, 0,
			flags) : IrPositionTable.intern(location.anchor,
			location.start, location.end, location.line, location.column, location.endLine, location.endColumn,
			flags | IrPositionTable.LOCATED | (location.generatedText ? IrPositionTable.GENERATED_TEXT : 0));
		provenance.positionId = id;
		return new IrPosition(id);
	}

	/** A position the compiler made for `reason`, at no source location. */
	public static function generated(reason:String):IrPosition
		return new IrPosition(IrPositionTable.intern(0, 0, 0, 0, 0, 0, 0,
			IrPositionTable.GENERATED | IrSymbol.of(reason).id << IrPositionTable.REASON_SHIFT));

	/** This position's location, as a row the compiler generated for `reason`. */
	public function asGenerated(reason:String):IrPosition {
		var flags = IrPositionTable.field(this,
			IrPositionTable.FLAGS) & (IrPositionTable.LOCATED | IrPositionTable.GENERATED_TEXT);
		return new IrPosition(IrPositionTable.intern(field(IrPositionTable.ANCHOR), field(IrPositionTable.START),
			field(IrPositionTable.END), field(IrPositionTable.LINE), field(IrPositionTable.COLUMN),
			field(IrPositionTable.END_LINE),
			field(IrPositionTable.END_COLUMN),
			flags | IrPositionTable.GENERATED | IrSymbol.of(reason).id << IrPositionTable.REASON_SHIFT));
	}

	inline function field(index:Int):Int
		return IrPositionTable.field(this, index);

	/** Whether the position has a source location. */
	public inline function located():Bool
		return field(IrPositionTable.FLAGS) & IrPositionTable.LOCATED != 0;

	/** Whether the compiler generated the row (`CompilerGenerated`), rather than translating source. */
	public inline function isGenerated():Bool
		return field(IrPositionTable.FLAGS) & IrPositionTable.GENERATED != 0;

	/** Why the compiler generated the row, or null for a translation of source. */
	public function generatedReason():Null<String>
		return isGenerated() ? IrSymbol.at(field(IrPositionTable.FLAGS) >>> IrPositionTable.REASON_SHIFT).name : null;

	/** The location's anchor (`SourceLocation.anchor`); meaningful only when `located`. */
	public inline function anchor():Int
		return field(IrPositionTable.ANCHOR);

	public inline function start():Int
		return field(IrPositionTable.START);

	public inline function end():Int
		return field(IrPositionTable.END);

	public inline function line():Int
		return field(IrPositionTable.LINE);

	public inline function column():Int
		return field(IrPositionTable.COLUMN);

	public inline function endLine():Int
		return field(IrPositionTable.END_LINE);

	public inline function endColumn():Int
		return field(IrPositionTable.END_COLUMN);

	/** Whether the location's span is text the compiler wrote (`SourceLocation.generatedText`). */
	public inline function generatedText():Bool
		return field(IrPositionTable.FLAGS) & IrPositionTable.GENERATED_TEXT != 0;

	/** The location as an object, for a reader of objects; null when the position has none. */
	public function location():Null<SourceLocation>
		return located() ? new SourceLocation(anchor(), start(), end(), line(), column(), endLine(), endColumn(),
			generatedText()) : null;

	/** The position as an object, for a reader of objects (decoding); it knows its id, so encoding it again interns nothing. */
	public function provenance():SourceProvenance {
		var reason = generatedReason();
		var made = new SourceProvenance(location(), reason == null ? UserSource : CompilerGenerated(reason));
		made.positionId = this;
		return made;
	}
}

/** The interned positions: eight integers each, in chunks that never move, and a hash of them for interning. */
@:nullSafety(Strict)
@:allow(compiler.ir.model.IrPosition)
private class IrPositionTable {
	static inline final ANCHOR = 0;
	static inline final START = 1;
	static inline final END = 2;
	static inline final LINE = 3;
	static inline final COLUMN = 4;
	static inline final END_LINE = 5;
	static inline final END_COLUMN = 6;
	static inline final FLAGS = 7;
	static inline final FIELDS = 8;

	static inline final LOCATED = 1;
	static inline final GENERATED_TEXT = 2;
	static inline final GENERATED = 4;
	static inline final REASON_SHIFT = 3;

	static inline final CHUNK_BITS = 12;
	static inline final CHUNK_SIZE = 1 << CHUNK_BITS;

	@:processWide("guards interning, which the compile and census threads may both do")
	static final lock = new Mutex();

	/**
	 * The fields of the interned positions, `FIELDS` per id, in chunks: the outer array is made at its full length and a chunk
	 * never moves once made, so `field`, which every read of a row's position goes through, needs no lock. An id reaches a
	 * reader only after `intern` stored it.
	 */
	@:processWide("interned positions, by id: the chunks only fill")
	static final chunks:Array<Null<Array<Int>>> = [for (_ in 0...1 << 14) null];

	@:processWide("how many positions are interned, written under the lock")
	static var count = 0;

	/** Open addressing by the hash of the fields: an id, or -1 for an empty slot; its length a power of two. */
	@:processWide("the interning hash, read and replaced under the lock")
	static var slots:Array<Int> = emptySlots(1 << 12);

	static function emptySlots(size:Int):Array<Int> {
		var made:Array<Int> = [];
		made.resize(size);
		for (index in 0...size)
			made[index] = -1;
		return made;
	}

	static inline function field(id:Int, index:Int):Int {
		var chunk = chunks[id >> CHUNK_BITS];
		if (chunk == null)
			throw new InternalError('No IR position $id');
		return chunk[(id & (CHUNK_SIZE - 1)) * FIELDS + index];
	}

	static function intern(anchor:Int, start:Int, end:Int, line:Int, column:Int, endLine:Int, endColumn:Int,
			flags:Int):Int {
		var hash = anchor;
		hash = hash * 31 + start;
		hash = hash * 31 + end;
		hash = hash * 31 + line;
		hash = hash * 31 + column;
		hash = hash * 31 + endLine;
		hash = hash * 31 + endColumn;
		hash = hash * 31 + flags;
		hash ^= hash >>> 16;
		lock.acquire();
		var mask = slots.length - 1, slot = hash & mask;
		while (true) {
			var id = slots[slot];
			if (id < 0)
				break;
			var chunk = chunks[id >> CHUNK_BITS];
			if (chunk != null) {
				var at = (id & (CHUNK_SIZE - 1)) * FIELDS;
				if (chunk[at + ANCHOR] == anchor && chunk[at + START] == start && chunk[at + END] == end
					&& chunk[at + LINE] == line
					&& chunk[at + COLUMN] == column && chunk[at + END_LINE] == endLine
					&& chunk[at + END_COLUMN] == endColumn
					&& chunk[at + FLAGS] == flags) {
					lock.release();
					return id;
				}
			}
			slot = (slot + 1) & mask;
		}
		var id = count, chunk = chunks[id >> CHUNK_BITS];
		if (chunk == null) {
			if (id >> CHUNK_BITS >= chunks.length) {
				lock.release();
				throw new InternalError('More than ${chunks.length * CHUNK_SIZE} IR positions');
			}
			var made:Array<Int> = [];
			made.resize(CHUNK_SIZE * FIELDS);
			chunks[id >> CHUNK_BITS] = made;
			chunk = made;
		}
		var at = (id & (CHUNK_SIZE - 1)) * FIELDS;
		chunk[at + ANCHOR] = anchor;
		chunk[at + START] = start;
		chunk[at + END] = end;
		chunk[at + LINE] = line;
		chunk[at + COLUMN] = column;
		chunk[at + END_LINE] = endLine;
		chunk[at + END_COLUMN] = endColumn;
		chunk[at + FLAGS] = flags;
		slots[slot] = id;
		count = id + 1;
		if (count * 2 > slots.length)
			grow();
		lock.release();
		return id;
	}

	/** Doubles the hash, under the lock. */
	static function grow():Void {
		var larger = emptySlots(slots.length * 2), mask = larger.length - 1;
		for (id in 0...count) {
			var chunk = chunks[id >> CHUNK_BITS];
			if (chunk == null)
				continue;
			var at = (id & (CHUNK_SIZE - 1)) * FIELDS, hash = chunk[at + ANCHOR];
			for (index in 1...FIELDS)
				hash = hash * 31 + chunk[at + index];
			hash ^= hash >>> 16;
			var slot = hash & mask;
			while (larger[slot] >= 0)
				slot = (slot + 1) & mask;
			larger[slot] = id;
		}
		slots = larger;
	}
}

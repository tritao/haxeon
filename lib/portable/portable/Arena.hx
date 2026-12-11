package portable;

#if haxeon
/**
 * Scratch memory handed out by bump allocation, whichever compiler built the program: `std.memory.Arena` under Haxeon,
 * whose views are structs, so an allocation makes no object. Stock Haxe gets a small arena of the same API below.
 */
typedef Arena = std.memory.Arena;

/** Saved position of a `portable.Arena`, passed to `restore`. */
typedef ArenaMark = std.memory.Arena.ArenaMark;

/** Byte view allocated from a `portable.Arena`. */
typedef ArenaBytes = std.memory.Arena.ArenaBytes;

/** 32-bit integer view allocated from a `portable.Arena`. */
typedef ArenaInts = std.memory.Arena.ArenaInts;

/** 64-bit float view allocated from a `portable.Arena`. */
typedef ArenaFloats = std.memory.Arena.ArenaFloats;
#else
import haxe.io.Bytes;

/**
 * `std.memory.Arena`'s API for stock Haxe, which has no structs: views are small objects over chunks of `Bytes`. Memory
 * is given back in bulk by `restore`, `reset`, `trim` and `dispose`, as there; reused memory is not cleared. Marks are
 * not checked against the arena's scopes.
 */
class Arena {
	/** The largest chunk that `initialCapacity` doubles to. */
	static inline final GROWN_CHUNK = 4194304;

	final chunks:Array<Bytes> = [];

	/** For each chunk the allocations reached since the last `reset`, the bytes used in the chunks before it. */
	final usedBefore:Array<Int> = [];

	final initialCapacity:Int;
	var current = 0;
	var position = 0;
	var nextCapacity:Int;
	var disposed = false;

	public function new(initialCapacity:Int = 65536) {
		if (initialCapacity <= 0)
			throw 'an arena must start with at least 1 byte, not $initialCapacity';
		this.initialCapacity = initialCapacity;
		nextCapacity = initialCapacity;
		addChunk(0);
	}

	public function allocBytes(byteLength:Int, align:Int = 8):ArenaBytes {
		var at = place(byteLength, align);
		return new ArenaBytes(chunks[current], at, byteLength);
	}

	public function allocInts(count:Int):ArenaInts {
		var at = place(count << 2, 4);
		return new ArenaInts(chunks[current], at, count);
	}

	public function allocFloats(count:Int):ArenaFloats {
		var at = place(count << 3, 8);
		return new ArenaFloats(chunks[current], at, count);
	}

	public function save():ArenaMark {
		checkOpen();
		return new ArenaMark(current, position);
	}

	public function restore(mark:ArenaMark):Void {
		checkOpen();
		current = mark.chunk;
		position = mark.position;
	}

	public function reset():Void {
		checkOpen();
		current = 0;
		position = 0;
	}

	public function trim():Void {
		checkOpen();
		chunks.resize(1);
		usedBefore.resize(1);
		nextCapacity = grown(initialCapacity);
		reset();
	}

	public function dispose():Void {
		chunks.splice(0, chunks.length);
		usedBefore.splice(0, usedBefore.length);
		disposed = true;
	}

	public function usedBytes():Int {
		checkOpen();
		return usedBefore[current] + position;
	}

	public function capacityBytes():Int {
		var total = 0;
		for (chunk in chunks)
			total += chunk.length;
		return total;
	}

	/** Where `byteLength` bytes aligned to `align` start in the current chunk, after moving the position past them. */
	function place(byteLength:Int, align:Int):Int {
		checkOpen();
		if (byteLength < 0 || align <= 0 || (align & (align - 1)) != 0)
			throw 'invalid arena allocation of $byteLength bytes aligned to $align';
		var at = (position + align - 1) & -align;
		if (at <= chunks[current].length - byteLength) {
			position = at + byteLength;
			return at;
		}
		var index = current + 1;
		while (index < chunks.length && chunks[index].length < byteLength)
			index++;
		if (index == chunks.length)
			addChunk(byteLength);
		usedBefore[index] = usedBefore[current] + position;
		current = index;
		position = byteLength;
		return 0;
	}

	function addChunk(byteLength:Int):Void {
		var size = nextCapacity;
		if (byteLength > size)
			size = byteLength;
		else
			nextCapacity = grown(nextCapacity);
		var chunk = Bytes.alloc(size);
		chunk.fill(0, size, 0);
		chunks.push(chunk);
		usedBefore.push(0);
	}

	function checkOpen():Void {
		if (disposed)
			throw "the arena is disposed";
	}

	static function grown(size:Int):Int
		return size >= GROWN_CHUNK ? size : (size > GROWN_CHUNK >> 1 ? GROWN_CHUNK : size << 1);
}

/** A position in an `Arena`, which `restore` returns to. */
class ArenaMark {
	public final chunk:Int;
	public final position:Int;

	public function new(chunk:Int, position:Int) {
		this.chunk = chunk;
		this.position = position;
	}
}

/** `length` bytes an `Arena` allocated; a position outside them throws. */
class ArenaBytes {
	final chunk:Bytes;
	final offset:Int;

	public final length:Int;

	public function new(chunk:Bytes, offset:Int, length:Int) {
		this.chunk = chunk;
		this.offset = offset;
		this.length = length;
	}

	public inline function get(position:Int):Int {
		if (position < 0 || position >= length)
			outsideView();
		return chunk.get(offset + position);
	}

	public inline function set(position:Int, value:Int):Void {
		if (position < 0 || position >= length)
			outsideView();
		chunk.set(offset + position, value);
	}

	public inline function fill(value:Int):Void
		chunk.fill(offset, length, value);
}

/** `length` 32-bit integers an `Arena` allocated; an index outside them throws. */
class ArenaInts {
	final chunk:Bytes;
	final offset:Int;

	public final length:Int;

	public function new(chunk:Bytes, offset:Int, length:Int) {
		this.chunk = chunk;
		this.offset = offset;
		this.length = length;
	}

	public inline function get(index:Int):Int {
		if (index < 0 || index >= length)
			outsideView();
		return chunk.getInt32(offset + (index << 2));
	}

	public inline function set(index:Int, value:Int):Void {
		if (index < 0 || index >= length)
			outsideView();
		chunk.setInt32(offset + (index << 2), value);
	}

	public inline function fill(value:Int):Void {
		for (index in 0...length)
			chunk.setInt32(offset + (index << 2), value);
	}
}

/** `length` 64-bit floats an `Arena` allocated; an index outside them throws. */
class ArenaFloats {
	final chunk:Bytes;
	final offset:Int;

	public final length:Int;

	public function new(chunk:Bytes, offset:Int, length:Int) {
		this.chunk = chunk;
		this.offset = offset;
		this.length = length;
	}

	public inline function get(index:Int):Float {
		if (index < 0 || index >= length)
			outsideView();
		return chunk.getDouble(offset + (index << 3));
	}

	public inline function set(index:Int, value:Float):Void {
		if (index < 0 || index >= length)
			outsideView();
		chunk.setDouble(offset + (index << 3), value);
	}

	public inline function fill(value:Float):Void {
		for (index in 0...length)
			chunk.setDouble(offset + (index << 3), value);
	}
}

/** What a view's accessors throw for a position or index outside the view. */
private function outsideView():Void
	throw "the position or index is outside the arena view";
#end

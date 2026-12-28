package std.memory;

import std.bytes.Bytes;

#if !wasm
@:hlNative("haxeon_runtime", "__arena_chunk")
internal extern function nativeChunk(length:Int):Bytes;

@:hlNative("haxeon_runtime", "__arena_discard") @:noGc
internal extern function nativeDiscard(chunk:Bytes):Void;

@:hlNative("haxeon_runtime", "__arena_release")
internal extern function nativeRelease(chunk:Bytes):Void;
#end

/**
 * A bump allocator for scratch memory: bytes, integers, floats and flat values handed out as views (`ArenaBytes`,
 * `ArenaInts`, `ArenaFloats`, `ArenaSlice`) that are structs, so an allocation moves a position and makes no object. Its memory is a few chunks of
 * `Bytes`, which hold no pointers: the collector never scans them. On native targets a chunk of 64 KiB or more is memory
 * of the system's outside the collector's heap, so it does not bring a collection nearer either. The first chunk has `initialCapacity` bytes; each later one is twice the last, up to 4 MiB, or as
 * large as an allocation that needs more.
 *
 * Memory is given back in bulk: `restore` to a `save`d mark ends a nested scope, `reset` ends everything, and both keep
 * the chunks for the allocations that follow, so a loop that allocates and resets the same amount each time allocates
 * no chunk after its first round. `trim` also gives back every chunk but the first, and `dispose` all of them. The memory
 * under large chunks goes back to the system at once: all of it with `trim` and `dispose`, and with `reset` what the
 * chunks after the first held, which are then filled afresh. An arena reset often should start as large as a round needs.
 *
 * The views are borrowed: they stay in locals, arguments and results, and reading one after a `reset`, `trim` or `dispose` of
 * its arena, or an `await`, is an error (E1037) where the compiler sees the call. It does not see one made in another
 * function, nor what a `restore` ends: after those, the view reads and writes whatever was allocated over it since, and after
 * a `trim` or `dispose` that gave its chunk back it reads what it held or throws. It never reaches memory outside its chunk. Reused memory is not cleared, though after a `reset` it may be
 * zero; a chunk's own is zero when it is made. Every target has the same arena. It belongs to one thread.
 *
 * Using a disposed arena throws, as do an allocation of a negative size and an alignment that is not a power of two up
 * to 4096.
 */
class Arena implements Disposable {
	/** The largest chunk that `initialCapacity` doubles to. */
	static inline final GROWN_CHUNK = 4194304;

	/** The largest alignment an allocation may ask for. */
	static inline final MAX_ALIGNMENT = 4096;

	/** The least capacity of a chunk with memory of the system's (`makeChunk`). */
	static inline final SYSTEM_CHUNK = 65536;

	/** The most bytes the arena holds in all its chunks, and so the most one allocation takes. */
	static inline final MAX_BYTES = 0x7FFFF000;

	/** Every chunk, in the order allocations use them. */
	final chunks:Array<Bytes> = [];

	/** For each chunk the allocations reached since the last `reset`, the bytes used in the chunks before it. */
	final usedBefore:Array<Int> = [];

	/**
	 * For each chunk, the stamp of the last time allocations entered it. A chunk is on the allocations' path when its
	 * stamp is not older than the first chunk's, which `reset` stamps; `restore` stamps the chunks it leaves older.
	 */
	final entries:Array<Int> = [];

	/** The capacity the first chunk gets, again after `trim`. */
	final initialCapacity:Int;

	/** The index of the chunk allocations come from. */
	var current = 0;

	/** The last chunk allocations reached since the last `reset`: those after it hold nothing `reset` has to give back. */
	var reached = 0;

	/** `chunks[current]`; once disposed, an empty chunk, so that the arena holds none of its chunks. */
	var chunk:Bytes;

	/** Where in `chunk` the next allocation may start. */
	var position = 0;

	/** `chunk`'s length; -1 once disposed, which no allocation fits. */
	var limit = -1;

	/** The capacity of the next chunk made at the standard size. */
	var nextCapacity:Int;

	/** The bytes in all chunks. */
	var capacity = 0;

	/** The last stamp given out, counting every entry into a chunk; it may wrap, so stamps compare by difference. */
	var stamps = 0;

	/**
	 * An arena whose first chunk, made now, has `initialCapacity` bytes (64 KiB unless given). Throws for a capacity
	 * that is not positive, or not below 2 GiB.
	 */
	public function new(initialCapacity:Int = 65536) {
		if (initialCapacity <= 0 || initialCapacity > MAX_BYTES)
			throw Exception('an arena must start with 1 to $MAX_BYTES bytes, not $initialCapacity');
		this.initialCapacity = initialCapacity;
		// The first chunk, entered, as `addChunk` then `enterFirst` would leave it.
		nextCapacity = grown(initialCapacity);
		chunk = makeChunk(initialCapacity);
		chunks.push(chunk);
		usedBefore.push(0);
		entries.push(++stamps);
		capacity = initialCapacity;
		limit = initialCapacity;
	}

	/**
	 * `byteLength` bytes, starting at a multiple of `align` (a power of two up to 4096, 8 unless given) within their
	 * chunk. They are zero the first time a chunk hands them out, and hold what was last written there when reused.
	 */
	public function allocBytes(byteLength:Int, align:Int = 8):ArenaBytes {
		var at = place(byteLength, align);
		return ArenaBytes(chunk, at, byteLength);
	}

	/** `count` 32-bit integers, 4-aligned; zero or reused, as `allocBytes`'s bytes. */
	public function allocInts(count:Int):ArenaInts {
		if (count < 0 || count > MAX_BYTES >> 2)
			invalidCount(count);
		var at = place(count << 2, 4);
		return ArenaInts(chunk, at, count);
	}

	/** `count` 64-bit floats, 8-aligned; zero or reused, as `allocBytes`'s bytes. */
	public function allocFloats(count:Int):ArenaFloats {
		if (count < 0 || count > MAX_BYTES >> 3)
			invalidCount(count);
		var at = place(count << 3, 8);
		return ArenaFloats(chunk, at, count);
	}

	/**
	 * `count` values of the flat type `T`: a number, a Bool, or a struct whose fields are all flat (see `Bytes.sizeOf`).
	 * Each takes `Bytes.sizeOf<T>()` bytes, and the first starts at a multiple of `Bytes.alignOf<T>()`; zero or reused, as
	 * `allocBytes`'s bytes.
	 */
	public function alloc<T:Portable>(count:Int):ArenaSlice<T> {
		var stride = Bytes.sizeOf<T>();
		if (count < 0 || stride > 0 && count > MAX_BYTES / stride)
			invalidCount(count);
		var at = place(count * stride, Bytes.alignOf<T>());
		return ArenaSlice<T>(chunk, at, count);
	}

	/**
	 * `allocBytes` from the chunks the arena holds: it never makes a chunk, so it allocates nothing on the collector's heap and
	 * may be called from a `@:noGc` function. Throws when no chunk has room (`hasRoom`): `Arena(capacity)` makes the room.
	 */
	@:noGc public function takeBytes(byteLength:Int, align:Int = 8):ArenaBytes {
		var at = placeHeld(byteLength, align);
		return ArenaBytes(chunk, at, byteLength);
	}

	/** `allocInts` from the chunks the arena holds, as `takeBytes`. */
	@:noGc public function takeInts(count:Int):ArenaInts {
		if (count < 0 || count > MAX_BYTES >> 2)
			invalidCount(count);
		var at = placeHeld(count << 2, 4);
		return ArenaInts(chunk, at, count);
	}

	/** `allocFloats` from the chunks the arena holds, as `takeBytes`. */
	@:noGc public function takeFloats(count:Int):ArenaFloats {
		if (count < 0 || count > MAX_BYTES >> 3)
			invalidCount(count);
		var at = placeHeld(count << 3, 8);
		return ArenaFloats(chunk, at, count);
	}

	/** `alloc` from the chunks the arena holds, as `takeBytes`. */
	@:noGc public function take<T:Portable>(count:Int):ArenaSlice<T> {
		var stride = Bytes.sizeOf<T>();
		if (count < 0 || stride > 0 && count > MAX_BYTES / stride)
			invalidCount(count);
		var at = placeHeld(count * stride, Bytes.alignOf<T>());
		return ArenaSlice<T>(chunk, at, count);
	}

	/** Whether `takeBytes(byteLength, align)` finds room now. */
	@:noGc public function hasRoom(byteLength:Int, align:Int = 8):Bool {
		checkRequest(byteLength, align);
		return byteLength == 0 || ((position + align - 1) & -align) <= limit - byteLength
			|| nextWithRoom(byteLength) < chunks.length;
	}

	/** The arena's position now, for `restore` to give back everything allocated after it. */
	@:noGc public function save():ArenaMark {
		checkOpen();
		return ArenaMark(this, current, entries[current], position);
	}

	/**
	 * Gives back everything allocated since `mark` was saved, keeping the chunks. Scopes nest: restoring an outer mark
	 * ends the inner ones too. Throws for a mark of another arena, one saved before the last `reset` or `trim`, or one
	 * in a scope an earlier `restore` already ended.
	 */
	@:noGc public function restore(mark:ArenaMark):Void {
		checkOpen();
		var index = mark.chunk;
		if (mark.arena != this || index < 0 || index > current || entries[index] != mark.stamp
			|| mark.stamp - entries[0] < 0 || mark.position < 0
			|| mark.position > (index == current ? position : chunks[index].length))
			closedMark();
		// The chunks after the mark's leave the path: a mark saved in one of them was in a scope that has ended.
		for (later in index + 1...current + 1)
			entries[later] = entries[0] - 1;
		current = index;
		chunk = chunks[index];
		limit = chunk.length;
		position = mark.position;
	}

	/**
	 * Gives back everything allocated, keeping every chunk for what is allocated next, but of the large ones after the first
	 * only their place: the memory they held goes back to the system.
	 */
	@:noGc public function reset():Void {
		checkOpen();
		#if !wasm
		for (index in 1...reached + 1)
			if (chunks[index].length >= SYSTEM_CHUNK)
				nativeDiscard(chunks[index]);
		#end
		enterFirst();
	}

	/**
	 * Gives back everything allocated, and every chunk but the first; later chunks grow from the first's size again.
	 */
	public function trim():Void {
		checkOpen();
		releaseFrom(1);
		usedBefore.truncate(1);
		entries.truncate(1);
		capacity = chunks[0].length;
		nextCapacity = grown(initialCapacity);
		enterFirst();
	}

	/**
	 * Gives back every chunk: a large one to the system now, a small one once the collector finds no view of it. The arena may
	 * not be used afterwards, but disposing of it again does nothing.
	 */
	public function dispose():Void {
		if (isDisposed())
			return;
		releaseFrom(0);
		usedBefore.truncate(0);
		entries.truncate(0);
		chunk = Bytes.alloc(0);
		current = 0;
		position = 0;
		limit = -1;
		capacity = 0;
	}

	/** Whether `dispose` was called. */
	@:noGc public function isDisposed():Bool
		return limit < 0;

	/** The bytes allocated since the last `reset`, alignment padding included, less what `restore` gave back. */
	@:noGc public function usedBytes():Int {
		checkOpen();
		return usedBefore[current] + position;
	}

	/** The bytes the arena's chunks hold, used or not. */
	@:noGc public function capacityBytes():Int {
		checkOpen();
		return capacity;
	}

	/** Where `byteLength` bytes aligned to `align` start in `chunk`, after moving the position past them. */
	inline function place(byteLength:Int, align:Int):Int {
		// Positions stay below MAX_BYTES, so with a valid alignment the rounding cannot overflow.
		var at = (position + align - 1) & -align;
		if (byteLength >= 0 && align > 0 && align <= MAX_ALIGNMENT && (align & (align - 1)) == 0
			&& at <= limit - byteLength) {
			position = at + byteLength;
			return at;
		}
		return placeInNextChunk(byteLength, align);
	}

	/**
	 * `place` when the current chunk has no room, or the arguments are wrong: the next chunk with room, made if none
	 * has.
	 */
	function placeInNextChunk(byteLength:Int, align:Int):Int {
		checkRequest(byteLength, align);
		// Nothing fits after the aligned position, and nothing needs to: an empty view at the end of the chunk.
		if (byteLength == 0)
			return limit;
		var index = nextWithRoom(byteLength);
		if (index == chunks.length)
			addChunk(byteLength);
		enter(index, byteLength);
		return 0;
	}

	/** `place` in the chunks the arena holds: never makes one, and throws when none has room. */
	@:noGc function placeHeld(byteLength:Int, align:Int):Int {
		checkRequest(byteLength, align);
		var at = (position + align - 1) & -align;
		if (at <= limit - byteLength) {
			position = at + byteLength;
			return at;
		}
		if (byteLength == 0)
			return limit;
		var index = nextWithRoom(byteLength);
		if (index == chunks.length)
			noRoom(byteLength);
		enter(index, byteLength);
		return 0;
	}

	@:noGc function checkRequest(byteLength:Int, align:Int):Void {
		checkOpen();
		if (byteLength < 0 || byteLength > MAX_BYTES)
			invalidLength(byteLength);
		if (align <= 0 || align > MAX_ALIGNMENT || (align & (align - 1)) != 0)
			invalidAlignment(align);
	}

	/**
	 * The next chunk with `byteLength` bytes, or `chunks.length`. One too small for this allocation is passed over until the
	 * scope that skipped it ends.
	 */
	@:noGc function nextWithRoom(byteLength:Int):Int {
		var index = current + 1;
		while (index < chunks.length && chunks[index].length < byteLength)
			index++;
		return index;
	}

	/** Allocations go on in chunk `index`, whose first `byteLength` bytes are taken: every alignment divides its start. */
	@:noGc function enter(index:Int, byteLength:Int):Void {
		usedBefore[index] = usedBefore[current] + position;
		entries[index] = ++stamps;
		current = index;
		if (index > reached)
			reached = index;
		chunk = chunks[index];
		limit = chunk.length;
		position = byteLength;
	}

	/**
	 * Adds a chunk with room for `byteLength` bytes: the next standard size, or exactly `byteLength` when that is more.
	 */
	function addChunk(byteLength:Int):Void {
		var growNext = byteLength <= nextCapacity;
		var size = growNext ? nextCapacity : byteLength;
		if (size > MAX_BYTES - capacity)
			throw Exception('an arena holds at most $MAX_BYTES bytes, and $size more would pass it');
		var allocated = makeChunk(size);
		if (growNext)
			nextCapacity = grown(nextCapacity);
		chunks.push(allocated);
		usedBefore.push(0);
		entries.push(0);
		capacity += size;
	}

	/** A chunk of `size` zero bytes: the system's memory when it is large, on native targets, else the collector's. */
	static function makeChunk(size:Int):Bytes {
		#if !wasm
		if (size >= SYSTEM_CHUNK)
			return nativeChunk(size);
		#end
		return Bytes.alloc(size);
	}

	/** Drops the chunks from `first` on, giving the system's memory back now. */
	function releaseFrom(first:Int):Void {
		#if !wasm
		for (index in first...chunks.length)
			if (chunks[index].length >= SYSTEM_CHUNK)
				nativeRelease(chunks[index]);
		#end
		chunks.truncate(first);
	}

	/** Allocations start over in the first chunk, whose new stamp takes every other chunk off the path. */
	@:noGc function enterFirst():Void {
		current = 0;
		reached = 0;
		chunk = chunks[0];
		limit = chunk.length;
		position = 0;
		entries[0] = ++stamps;
	}

	@:noGc function checkOpen():Void {
		if (isDisposed())
			disposed();
	}

	static function grown(size:Int):Int
		return size >= GROWN_CHUNK ? size : (size > GROWN_CHUNK >> 1 ? GROWN_CHUNK : size << 1);

	@:noReturn @:noGc static function closedMark():Void
		throw Exception("the mark is not an open scope of this arena");

	@:noReturn @:noGc static function disposed():Void
		throw Exception("the arena is disposed");

	@:noReturn @:noGc static function noRoom(byteLength:Int):Void
		throw Exception('no chunk the arena holds has room for $byteLength more bytes');

	@:noReturn @:noGc static function invalidLength(byteLength:Int):Void
		throw Exception('an arena allocation must be from 0 to $MAX_BYTES bytes, not $byteLength');

	@:noReturn @:noGc static function invalidAlignment(align:Int):Void
		throw Exception('an arena alignment must be a power of two up to $MAX_ALIGNMENT, not $align');

	@:noReturn @:noGc static function invalidCount(count:Int):Void
		throw Exception('an arena allocation of $count elements is negative or too large');
}

/** A position in an `Arena`, which `restore` returns to. */
struct ArenaMark {
	/** The arena it was saved in. */
	internal final arena:Arena;

	/** The chunk allocations came from. */
	internal final chunk:Int;

	/** That chunk's stamp then. */
	internal final stamp:Int;

	/** The position in that chunk. */
	internal final position:Int;

	@:noGc internal function new(arena:Arena, chunk:Int, stamp:Int, position:Int) {
		this.arena = arena;
		this.chunk = chunk;
		this.stamp = stamp;
		this.position = position;
	}
}

/**
 * `length` bytes an `Arena` allocated, read and written in place as `Bytes` are: positions count from the view's start,
 * numbers are little-endian, and a position or range outside the view throws. Copying a view copies where it points,
 * never the bytes.
 */
@:borrowedView
struct ArenaBytes {
	/** The chunk the bytes lie in. */
	final chunk:Bytes;

	/** Where in `chunk` the view starts. */
	final offset:Int;

	/** The number of bytes. */
	public final length:Int;

	@:noGc internal function new(chunk:Bytes, offset:Int, length:Int) {
		this.chunk = chunk;
		this.offset = offset;
		this.length = length;
	}

	/** The byte at `position`. */
	@:noGc public inline function get(position:Int):Int {
		if (position < 0 || position >= length)
			outsideView();
		return chunk.get(offset + position);
	}

	/** Sets the byte at `position` to `value`'s low 8 bits. */
	@:noGc public inline function set(position:Int, value:Int):Void {
		if (position < 0 || position >= length)
			outsideView();
		chunk.set(offset + position, value);
	}

	/** The 32-bit integer at `position`. */
	@:noGc public inline function getInt32(position:Int):Int {
		if (position < 0 || position > length - 4)
			outsideView();
		return chunk.getInt32(offset + position);
	}

	/** Sets the 32-bit integer at `position`. */
	@:noGc public inline function setInt32(position:Int, value:Int):Void {
		if (position < 0 || position > length - 4)
			outsideView();
		chunk.setInt32(offset + position, value);
	}

	/** The 64-bit float at `position`. */
	@:noGc public inline function getDouble(position:Int):Float {
		if (position < 0 || position > length - 8)
			outsideView();
		return chunk.getDouble(offset + position);
	}

	/** Sets the 64-bit float at `position`. */
	@:noGc public inline function setDouble(position:Int, value:Float):Void {
		if (position < 0 || position > length - 8)
			outsideView();
		chunk.setDouble(offset + position, value);
	}

	/** Sets every byte to `value`'s low 8 bits. */
	@:noGc public inline function fill(value:Int):Void
		chunk.fill(offset, length, value);

	/** Copies `count` bytes of `source` from `sourcePosition` to `position`. */
	@:noGc public inline function blit(position:Int, source:Bytes, sourcePosition:Int, count:Int):Void {
		if (position < 0 || count < 0 || count > length - position)
			outsideView();
		chunk.blit(offset + position, source, sourcePosition, count);
	}

	/** The `count` bytes from `position`, as a view of the same memory. */
	@:noGc public inline function view(position:Int, count:Int):ArenaBytes {
		if (position < 0 || count < 0 || count > length - position)
			outsideView();
		return ArenaBytes(chunk, offset + position, count);
	}

	/** A copy of the bytes, which the arena does not own. */
	public inline function toBytes():Bytes
		return chunk.sub(offset, length);
}

/**
 * `length` 32-bit integers an `Arena` allocated, read and written in place as an array's are; an index outside them
 * throws. Copying a view copies where it points, never the integers.
 */
@:borrowedView
struct ArenaInts {
	/** The chunk the integers lie in. */
	final chunk:Bytes;

	/** Where in `chunk` the first one starts. */
	final offset:Int;

	/** The number of integers. */
	public final length:Int;

	@:noGc internal function new(chunk:Bytes, offset:Int, length:Int) {
		this.chunk = chunk;
		this.offset = offset;
		this.length = length;
	}

	/** The integer at `index`. */
	@:noGc public inline function get(index:Int):Int {
		if (index < 0 || index >= length)
			outsideView();
		return chunk.getInt32(offset + (index << 2));
	}

	/** Sets the integer at `index`. */
	@:noGc public inline function set(index:Int, value:Int):Void {
		if (index < 0 || index >= length)
			outsideView();
		chunk.setInt32(offset + (index << 2), value);
	}

	/** Sets every integer to `value`. */
	@:noGc public inline function fill(value:Int):Void {
		for (index in 0...length)
			chunk.setInt32(offset + (index << 2), value);
	}
}

/**
 * `length` 64-bit floats an `Arena` allocated, read and written in place as an array's are; an index outside them
 * throws. Copying a view copies where it points, never the floats.
 */
@:borrowedView
struct ArenaFloats {
	/** The chunk the floats lie in. */
	final chunk:Bytes;

	/** Where in `chunk` the first one starts. */
	final offset:Int;

	/** The number of floats. */
	public final length:Int;

	@:noGc internal function new(chunk:Bytes, offset:Int, length:Int) {
		this.chunk = chunk;
		this.offset = offset;
		this.length = length;
	}

	/** The float at `index`. */
	@:noGc public inline function get(index:Int):Float {
		if (index < 0 || index >= length)
			outsideView();
		return chunk.getDouble(offset + (index << 3));
	}

	/** Sets the float at `index`. */
	@:noGc public inline function set(index:Int, value:Float):Void {
		if (index < 0 || index >= length)
			outsideView();
		chunk.setDouble(offset + (index << 3), value);
	}

	/** Sets every float to `value`. */
	@:noGc public inline function fill(value:Float):Void {
		for (index in 0...length)
			chunk.setDouble(offset + (index << 3), value);
	}
}

/**
 * `length` values of the flat type `T` an `Arena` allocated (`Arena.alloc`), each `Bytes.sizeOf<T>()` bytes, read and
 * written in place as an array's elements are: `get` makes a value of the bytes and `set` writes a value's fields to them,
 * so a value read is a copy, and changing it changes nothing in the slice. An index outside the slice throws. Copying a
 * slice copies where it points, never the values. It is an abstract of the struct `ArenaSliceView`, so its methods are
 * made for each `T`, and a slice is no object.
 */
@:borrowedView
abstract ArenaSlice<T>(ArenaSliceView) {
	/** The number of values. */
	public var length(get, never):Int;

	@:noGc inline function get_length():Int
		return this.length;

	@:noGc internal inline function new(chunk:Bytes, offset:Int, length:Int)
		this = ArenaSliceView(chunk, offset, length);

	/** The value at `index`. */
	@:noGc public inline function get(index:Int):T {
		if (index < 0 || index >= this.length)
			outsideView();
		return this.chunk.getStruct<T>(this.offset + index * Bytes.sizeOf<T>());
	}

	/** Sets the value at `index` to `value`. */
	@:noGc public inline function set(index:Int, value:T):Void {
		if (index < 0 || index >= this.length)
			outsideView();
		this.chunk.setStruct<T>(this.offset + index * Bytes.sizeOf<T>(), value);
	}

	/** The `length` values from `start`, as a slice of the same memory. */
	@:noGc public inline function slice(start:Int, length:Int):ArenaSlice<T> {
		if (start < 0 || length < 0 || length > this.length - start)
			outsideView();
		return ArenaSlice<T>(this.chunk, this.offset + start * Bytes.sizeOf<T>(), length);
	}

	/** Sets every byte of every value to zero: each number zero, each Bool false. */
	@:noGc public function clear():Void
		this.chunk.fill(this.offset, this.length * Bytes.sizeOf<T>(), 0);
}

/** Where an `ArenaSlice`'s values lie: the slice is one of these, a struct, so making one makes no object. */
@:borrowedView
struct ArenaSliceView {
	/** The chunk the values lie in. */
	internal final chunk:Bytes;

	/** Where in `chunk` the first one starts. */
	internal final offset:Int;

	/** The number of values. */
	internal final length:Int;

	@:noGc internal function new(chunk:Bytes, offset:Int, length:Int) {
		this.chunk = chunk;
		this.offset = offset;
		this.length = length;
	}
}

/** What a view's accessors throw for a position, index or range outside the view, a misuse. */
@:noReturn @:noGc function outsideView():Void
	throw Exception("the position or range is outside the arena view");

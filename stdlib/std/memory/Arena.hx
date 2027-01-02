package std.memory;

#if !wasm
import runtime.memory.RawPtr;
#end
import std.bytes.Bytes;
import std.bytes.BytesView;
#if !wasm
import std.bytes.BytesView.nativeHeld;
#end
import std.memory.ArenaList;
import std.memory.ArenaList.ArenaListView;

#if wasm
/**
 * A chunk on Wasm: the collector's memory, as there is no other. The mark is what lets `Arena` be `@:noGc` on every target; its
 * promise, that a chunk takes nothing from the collector, is kept on native targets.
 */
@:hlNative("haxeon_runtime", "__bytes_alloc") @:noGc
internal extern function collectedChunk(length:Int):Bytes;
#else
@:hlNative("haxeon_runtime", "__arena_header")
internal extern function nativeHeader(first:Null<Bytes>):Bytes;

@:hlNative("haxeon_runtime", "__arena_fill") @:noGc
internal extern function nativeFill(header:Bytes, length:Int):Bool;

@:hlNative("haxeon_runtime", "__arena_discard") @:noGc
internal extern function nativeDiscard(chunk:Bytes):Void;

@:hlNative("haxeon_runtime", "__arena_release") @:noGc
internal extern function nativeRelease(chunk:Bytes):Void;
#end

/**
 * A bump allocator for scratch memory: `alloc<T>` hands out flat values, numbers among them, and `allocBytes` bytes, as
 * `ArenaSlice` views. A view is a struct, so an allocation moves a position and makes no object. Everything but making an arena is
 * `@:noGc`: on native targets its memory is the system's, outside the collector's heap, and growing takes nothing from the
 * collector either. The first chunk has `initialCapacity` bytes; each later one is twice the last, or as large as an
 * allocation that needs more.
 *
 * Memory is given back in bulk: `restore` to a `save`d mark ends a nested scope, `reset` ends everything, and both keep
 * the chunks for the allocations that follow, so a loop that allocates and resets the same amount each time allocates
 * no chunk after its first round. `trim` also gives back every chunk but the first, and `dispose` all of them, to the system
 * at once; so does `reset` with what chunks of 64 KiB or more after the first held, which are then filled afresh. An arena reset
 * often should start as large as a round needs. An arena dropped without `dispose` keeps its memory until the collector finds it;
 * once all arenas hold 256 MiB, the next chunk brings a collection to look for those.
 *
 * The views are borrowed: they stay in locals, arguments and results, and reading one after a `reset`, `trim` or `dispose` of
 * its arena, or an `await`, is an error (E1037) where the compiler sees the call. It does not see one made in another
 * function, nor what a `restore` ends: after those, the view reads and writes whatever was allocated over it since, and after
 * a `trim` or `dispose` that gave its chunk back it throws until the arena grows again (on Wasm it reads what it held). It never
 * reaches memory outside the arena's chunks. Reused memory is not cleared, though after a `reset` it may be zero; a chunk's own
 * is zero when it is made. It belongs to one thread.
 *
 * Using a disposed arena throws, as do an allocation of a negative size and an alignment that is not a power of two up
 * to 4096.
 */
final class Arena implements Disposable {
	/** The largest alignment an allocation may ask for. */
	static inline final MAX_ALIGNMENT = 4096;

	/** The most bytes the arena holds in all its chunks, and so the most one allocation takes. */
	static inline final MAX_BYTES = 0x7FFFF000;

	/**
	 * What each chunk is read through, in the order allocations use them: the first `count` are over the chunks held, the others
	 * empty. All there can ever be are made with the arena (`mostChunks`), so that growing makes none.
	 */
	internal final chunks:Array<Bytes> = [];

	/** How many chunks the arena holds. */
	var count = 0;

	#if wasm
	/** What stands for a chunk that is not held. */
	final none = Bytes.alloc(0);
	#end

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
	internal var current = 0;

	/** The last chunk allocations reached since the last `reset`: those after it hold nothing `reset` has to give back. */
	var reached = 0;

	/** `chunks[current]`. */
	var chunk:Bytes;

	/** Where in `chunk` the next allocation may start. */
	var position = 0;

	/** `chunk`'s length; -1 once disposed, which no allocation fits. */
	var limit = -1;

	/** The capacity of the next chunk, unless an allocation needs more. */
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
		for (_ in 0...mostChunks(initialCapacity)) {
			#if wasm
			chunks.push(none);
			#else
			chunks.push(nativeHeader(chunks.length == 0 ? null : chunks[0]));
			#end
			usedBefore.push(0);
			entries.push(0);
		}
		chunk = chunks[0];
		nextCapacity = initialCapacity;
		addChunk(initialCapacity);
		enterFirst();
	}

	/**
	 * `byteLength` bytes, starting at a multiple of `align`, a power of two up to 4096, within their chunk. They are zero the first
	 * time a chunk hands them out, and hold what was last written there when reused.
	 */
	@:noGc public function allocBytes(byteLength:Int, align:Int = 8):ArenaSlice<UInt8> {
		var at = place(byteLength, align);
		return ArenaSlice<UInt8>(chunk, at, byteLength);
	}

	/**
	 * `count` values of the flat type `T`: a number, a Bool, or a struct whose fields are all flat (see `Bytes.sizeOf`).
	 * Each takes `Bytes.sizeOf<T>()` bytes, and the first starts at a multiple of `Bytes.alignOf<T>()`; zero or reused, as
	 * `allocBytes`'s bytes.
	 */
	@:noGc public function alloc<T:Portable>(count:Int):ArenaSlice<T> {
		var stride = Bytes.sizeOf<T>();
		if (count < 0 || stride > 0 && count > MAX_BYTES / stride)
			invalidCount(count);
		var at = place(count * stride, Bytes.alignOf<T>());
		return ArenaSlice<T>(chunk, at, count);
	}

	/**
	 * An empty list of the flat type `T`, which grows in this arena as values are pushed. It has room for `capacity` values, which
	 * may be 0, before it has to.
	 */
	@:noGc public function list<T:Portable>(capacity:Int):ArenaList<T> {
		var header = alloc<Int>(ArenaListView.HEADER),
			view = ArenaListView(this, current, header.place());
		var values = alloc<T>(capacity);
		view.store(ArenaListView.LENGTH, 0);
		view.move(capacity, current, values.place());
		return ArenaList<T>(view);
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
			nativeDiscard(chunks[index]);
		#end
		enterFirst();
	}

	/**
	 * Gives back everything allocated, and every chunk but the first; later chunks grow from the first's size again.
	 */
	@:noGc public function trim():Void {
		checkOpen();
		releaseFrom(1);
		capacity = initialCapacity;
		nextCapacity = grown(initialCapacity);
		enterFirst();
	}

	/** Gives back every chunk. The arena may not be used afterwards, but disposing of it again does nothing. */
	@:noGc public function dispose():Void {
		if (isDisposed())
			return;
		releaseFrom(0);
		chunk = chunks[0];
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
	@:noGc internal inline function place(byteLength:Int, align:Int):Int {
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
	@:noGc function placeInNextChunk(byteLength:Int, align:Int):Int {
		checkRequest(byteLength, align);
		// Nothing fits after the aligned position, and nothing needs to: an empty view at the end of the chunk.
		if (byteLength == 0)
			return limit;
		var index = nextWithRoom(byteLength);
		if (index == count)
			addChunk(byteLength);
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
	 * The next chunk with `byteLength` bytes, or `count`. One too small for this allocation is passed over until the
	 * scope that skipped it ends.
	 */
	@:noGc function nextWithRoom(byteLength:Int):Int {
		var index = current + 1;
		while (index < count && chunks[index].length < byteLength)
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
	 * Adds a chunk with room for `byteLength` bytes: the next standard size, or `byteLength` when that is more. Each is so at
	 * least twice the last, which bounds their number (`mostChunks`); one that would pass the most an arena holds takes all that
	 * is left.
	 */
	@:noGc function addChunk(byteLength:Int):Void {
		var left = MAX_BYTES - capacity;
		if (byteLength > left)
			tooMuch(byteLength);
		var size = byteLength > nextCapacity ? byteLength : nextCapacity;
		if (size > left)
			size = left;
		#if wasm
		chunks[count] = collectedChunk(size);
		#else
		if (!nativeFill(chunks[count], size))
			outOfMemory(size);
		#end
		count++;
		capacity += size;
		nextCapacity = grown(size);
	}

	/** Gives back the chunks from `first` on. */
	@:noGc function releaseFrom(first:Int):Void {
		for (index in first...count)
		#if wasm
		chunks[index] = none;
		#else
		nativeRelease(chunks[index]);
		#end
		count = first;
	}

	/**
	 * How many chunks an arena can come to: with the first of `initialCapacity` bytes and each twice the last, those that
	 * fit in 2 GiB, and one that takes what is left.
	 */
	static function mostChunks(initialCapacity:Int):Int {
		var most = 32, halved = initialCapacity >> 1;
		while (halved > 0) {
			halved >>= 1;
			most--;
		}
		return most;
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

	@:noGc static function grown(size:Int):Int
		return size > MAX_BYTES >> 1 ? MAX_BYTES : size << 1;

	@:noReturn @:noGc static function closedMark():Void
		throw Exception("the mark is not an open scope of this arena");

	@:noReturn @:noGc static function disposed():Void
		throw Exception("the arena is disposed");

	@:noReturn @:noGc static function tooMuch(byteLength:Int):Void
		throw Exception('an arena holds at most $MAX_BYTES bytes, and $byteLength more would pass it');

	@:noReturn @:noGc static function outOfMemory(byteLength:Int):Void
		throw Exception('the system has no $byteLength bytes for an arena');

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
 * `length` values of the flat type `T` an `Arena` allocated, each `Bytes.sizeOf<T>()` bytes, read and written in place as
 * an array's elements are: `get` makes a value of the bytes and `set` writes a value's fields to them, so a value read is
 * a copy, and changing it changes nothing in the slice. An index outside the slice throws. Copying a slice copies where it
 * points, never the values.
 *
 * It is the one view an arena gives, whatever `T` is: `ArenaSlice<Int>`, `ArenaSlice<Float>`, `ArenaSlice<Vertex>`, and
 * `ArenaSlice<UInt8>` for `allocBytes`. `asView()` reads its bytes as other numbers, and `setStruct` and `setBytes` write them so.
 *
 * It is an abstract of the struct `ArenaSliceView`, so its methods are made for each `T`, and a slice is no object.
 * `std.collections.Span` is another type, over the elements of an `Array`: those lie in the collector's heap, in the array's own
 * layout, and may be of any type.
 */
@:borrowedView
abstract ArenaSlice<T>(ArenaSliceView) {
	/** The number of values. */
	public var length(get, never):Int;

	@:noGc inline function get_length():Int
		return this.length;

	@:noGc internal inline function new(chunk:Bytes, offset:Int, length:Int)
		this = ArenaSliceView(chunk, offset, length);

	/** Whether there are no values. */
	@:noGc public inline function isEmpty():Bool
		return this.length == 0;

	/** Where in its chunk the first value starts. */
	@:noGc internal inline function place():Int
		return this.offset;

	/** The value at `index`. */
	@:noGc public inline function get(index:Int):T {
		if (index < 0 || index >= this.length)
			outsideView();
		#if wasm
		return this.chunk.getStruct<T>(this.offset + index * Bytes.sizeOf<T>());
		#else
		return unsafe {
			held().byteOffset(this.offset).offset(index).load()
		};
		#end
	}

	/** Sets the value at `index` to `value`. */
	@:noGc public inline function set(index:Int, value:T):Void {
		if (index < 0 || index >= this.length)
			outsideView();
		#if wasm
		this.chunk.setStruct<T>(this.offset + index * Bytes.sizeOf<T>(), value);
		#else
		unsafe {
			held().byteOffset(this.offset).offset(index).store(value);
		}
		#end
	}

	/** Sets every value to `value`. */
	@:noGc public function fill(value:T):Void
		for (index in 0...this.length)
			set(index, value);

	#if !wasm
	/**
	 * Where the chunk is. All the values are inside it while it is held, so an access checks its index and that the chunk still
	 * reaches the slice's end, which it does not after a `trim` or `dispose`: then this throws. Asked for at each access, as any
	 * call may give the chunk back; a release build asks once before a loop whose calls are known not to (`IrLicm`).
	 */
	@:noGc inline function held():RawPtr<T> {
		var held = nativeHeld(this.chunk, this.offset + this.length * Bytes.sizeOf<T>());
		if (held.isNull())
			outsideView();
		return unsafe {
			held.castTo()
		};
	}
	#end

	/** Sets every byte of every value to zero: each number zero, each Bool false. */
	@:noGc public function clear():Void {
		if (this.length == 0)
			return;
		#if !wasm
		_ = held();
		#end
		this.chunk.fill(this.offset, this.length * Bytes.sizeOf<T>(), 0);
	}

	/** The `length` values from `start`, as a slice of the same memory. */
	@:noGc public inline function slice(start:Int, length:Int):ArenaSlice<T> {
		if (start < 0 || length < 0 || length > this.length - start)
			outsideView();
		return ArenaSlice<T>(this.chunk, this.offset + start * Bytes.sizeOf<T>(), length);
	}

	/** The values' bytes, to read in place: `Bytes.sizeOf<T>()` for each. */
	@:noGc public inline function asView():BytesView
		return BytesView(this.chunk, this.offset, this.length * Bytes.sizeOf<T>());

	/**
	 * Writes the flat `value` at byte `position` of the slice, whatever `T` is, as `Bytes.setStruct` does: a number, or a struct
	 * in its layout. Its type decides how many bytes are written. A value not all inside the slice throws, and nothing is written.
	 */
	@:noGc public inline function setStruct<V:Portable>(position:Int, value:V):Void {
		if (position < 0 || position > this.length * Bytes.sizeOf<T>() - Bytes.sizeOf<V>())
			outsideView();
		#if !wasm
		_ = held();
		#end
		this.chunk.setStruct<V>(this.offset + position, value);
	}

	/** Copies the bytes of `source` to byte `position` of the slice; throws, copying nothing, when they do not fit. */
	@:noGc public inline function setBytes(position:Int, source:BytesView):Void {
		if (position < 0 || position > this.length * Bytes.sizeOf<T>() - source.length)
			outsideView();
		#if !wasm
		if (source.length > 0)
			_ = held();
		#end
		source.copyTo(0, this.chunk, this.offset + position, source.length);
	}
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

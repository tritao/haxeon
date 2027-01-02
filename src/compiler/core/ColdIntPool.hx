package compiler.core;

/**
 * Append-only pool of 32-bit integers stored in fixed-size `IntColumn` chunks that move to `ColdArena` at idle.
 *
 * Unlike a single `IntColumn`, chunking guarantees that once existing chunks are moved to `ColdArena` (`capacity == 0`),
 * a subsequent warm edit appending a few ints starts a small fresh chunk instead of copying and re-allocating the entire
 * multi-megabyte pool back onto the GC heap.
 */
class ColdIntPool {
	/** Maximum entries per regular chunk (`1 << CHUNK_BITS` = 65,536 ints = 256 KB). */
	public static inline final CHUNK_BITS = 16;

	public static inline final CHUNK_LIMIT = 1 << CHUNK_BITS;
	static inline final OFFSET_MASK = CHUNK_LIMIT - 1;

	final chunks:Array<IntColumn> = [];
	var active:Null<IntColumn> = null;
	var activeIndex = -1;
	var activeCold = false;

	/** Chunk holding the slice appended by the last `append*` call (null if count == 0). */
	public var lastChunk(default, null):Null<IntColumn> = null;

	/** Starting index in `lastChunk` of the slice appended by the last `append*` call. */
	public var lastStart(default, null) = 0;

	/** Flat handle `(chunkIndex << CHUNK_BITS) | start` for the slice appended by the last `append*` call; -1 if empty. */
	public var lastHandle(default, null) = -1;

	public function new() {}

	function ensureRoom(count:Int):IntColumn {
		var current = active;
		if (current != null && !activeCold && current.length + count <= CHUNK_LIMIT)
			return current;
		var made = new IntColumn();
		var initial = activeCold ? 64 : (chunks.length > 0 ? CHUNK_LIMIT : 1024);
		made.reserve(count > initial ? count : initial);
		activeIndex = chunks.length;
		chunks.push(made);
		active = made;
		activeCold = false;
		return made;
	}

	/** Reserves `count` contiguous ints in one chunk and populates `lastChunk`, `lastStart`, `lastHandle`. */
	public function allocate(count:Int):IntColumn {
		var chunk = ensureRoom(count), start = chunk.length;
		chunk.resize(start + count);
		lastChunk = chunk;
		lastStart = start;
		lastHandle = count == 0 ? -1 : (activeIndex << CHUNK_BITS) | start;
		return chunk;
	}

	/** Appends `values` contiguously into one chunk and populates `lastChunk`, `lastStart`, `lastHandle`. */
	public function appendArray(values:Array<Int>):Void {
		var count = values.length;
		if (count == 0) {
			lastChunk = null;
			lastStart = 0;
			lastHandle = -1;
			return;
		}
		var chunk = ensureRoom(count), start = chunk.length;
		chunk.resize(start + count);
		for (i in 0...count)
			chunk[start + i] = values[i];
		lastChunk = chunk;
		lastStart = start;
		lastHandle = (activeIndex << CHUNK_BITS) | start;
	}

	/** Appends `first` followed immediately by `second` (if non-null) contiguously into one chunk. */
	public function appendPair(first:Array<Int>, second:Null<Array<Int>>):Void {
		var firstCount = first.length,
			secondCount = second == null ? 0 : second.length,
			total = firstCount + secondCount;
		if (total == 0) {
			lastChunk = null;
			lastStart = 0;
			lastHandle = -1;
			return;
		}
		var chunk = ensureRoom(total), start = chunk.length;
		chunk.resize(start + total);
		for (i in 0...firstCount)
			chunk[start + i] = first[i];
		if (second != null)
			for (i in 0...secondCount)
				chunk[start + firstCount + i] = second[i];
		lastChunk = chunk;
		lastStart = start;
		lastHandle = (activeIndex << CHUNK_BITS) | start;
	}

	/** Appends `count` entries from `source` starting at `sourceStart` contiguously into one chunk. */
	public function appendSlice(source:IntColumn, sourceStart:Int, count:Int):Void {
		if (count == 0) {
			lastChunk = null;
			lastStart = 0;
			lastHandle = -1;
			return;
		}
		var chunk = ensureRoom(count), start = chunk.length;
		chunk.resize(start + count);
		for (i in 0...count)
			chunk[start + i] = source[sourceStart + i];
		lastChunk = chunk;
		lastStart = start;
		lastHandle = (activeIndex << CHUNK_BITS) | start;
	}

	/** Whether `chunk` is already owned by this pool. */
	public function owns(chunk:IntColumn):Bool
		return active == chunk || chunks.contains(chunk);

	/** Chunk for a flat handle produced by `lastHandle`. */
	public inline function chunkOf(handle:Int):IntColumn
		return chunks[handle >>> CHUNK_BITS];

	/** Start offset within `chunkOf(handle)` for a flat handle produced by `lastHandle`. */
	public static inline function offsetOf(handle:Int):Int
		return handle & OFFSET_MASK;

	/** Reads entry `index` of the slice at `handle`. */
	public inline function get(handle:Int, index:Int):Int
		return chunks[handle >>> CHUNK_BITS][(handle & OFFSET_MASK) + index];

	/** Total number of 32-bit integers currently stored across all chunks. */
	public function totalEntries():Int {
		var total = 0;
		for (chunk in chunks)
			total += chunk.length;
		return total;
	}

	/** Moves all chunks out of the heap into `ColdArena` when active, marking the active chunk cold so future appends use a new small chunk. */
	public function keepCold():Void {
		if (ColdArena.active() == null)
			return;
		for (chunk in chunks)
			chunk.keepCold();
		if (active != null)
			activeCold = true;
	}

	/** Drops all chunks. */
	public function clear():Void {
		chunks.truncate(0);
		active = null;
		activeIndex = -1;
		activeCold = false;
		lastChunk = null;
		lastStart = 0;
		lastHandle = -1;
	}
}

package std.bytes;

import std.bytes.BytesBounds.outsideBounds;

/**
 * A chunked, zero-reallocation byte builder. Instead of growing and copying a single contiguous buffer as bytes are
 * appended, `SegmentedBytes` allocates chunks on demand and flattens them once when `toBytes()` is called, or never when
 * its segments are written out one by one (`segmentBytes`, `segmentLength`). Multi-byte integers are written little-endian.
 *
 * `addShared` takes a whole `Bytes` by reference instead of copying it, so a large result put together from parts that
 * already exist costs only the list of them. The caller guarantees that shared bytes are never changed afterwards.
 */
class SegmentedBytes {
	static inline final FIRST_CHUNK_SIZE = 256;
	static inline final LARGEST_CHUNK_SIZE = 262144;

	/** Fewer shared bytes than this are copied: a segment costs more than the copy. */
	static inline final SHARED_MINIMUM = 4096;

	/** The size of every chunk, or 0 for chunks that double from `FIRST_CHUNK_SIZE` to `LARGEST_CHUNK_SIZE`. */
	final chunkSize:Int;
	var nextChunkSize = FIRST_CHUNK_SIZE;
	var chunks:Array<Bytes> = [];
	var lengths:Array<Int> = [];

	/** The last chunk while bytes may be added to it; null when there is none, or it is shared. */
	var current:Null<Bytes> = null;
	var currentOffset = 0;
	var totalLength = 0;

	/** Total number of bytes appended so far. */
	public var length:Int {
		get return totalLength;
	}

	/** Number of segments currently held: allocated chunks and shared `Bytes`. */
	public var segmentCount:Int {
		get return chunks.length;
	}

	/** Creates an empty builder whose chunks are at least `chunkSize` bytes; by default each is larger than the last. */
	public function new(?chunkSize:Int) {
		if (chunkSize != null && chunkSize <= 0)
			throw Exception('SegmentedBytes chunkSize must be positive, got $chunkSize');
		this.chunkSize = chunkSize ?? 0;
	}

	/** Appends the low 8 bits of `byte`. */
	public function addByte(byte:Int):Void {
		var chunk = ensureChunk(1);
		chunk.set(currentOffset++, byte);
		lengths[lengths.length - 1] = currentOffset;
		totalLength++;
	}

	/** Appends `value` as 4 bytes, little-endian. */
	public function addInt32(value:Int):Void {
		var chunk = current;
		if (chunk != null && chunk.length - currentOffset >= 4) {
			chunk.setInt32(currentOffset, value);
			currentOffset += 4;
			lengths[lengths.length - 1] = currentOffset;
			totalLength += 4;
			return;
		}
		addByte(value & 0xFF);
		addByte((value >>> 8) & 0xFF);
		addByte((value >>> 16) & 0xFF);
		addByte((value >>> 24) & 0xFF);
	}

	/** Appends `text` in UTF-8, without its length. */
	public function addString(text:String):Void {
		var size = text.byteLength();
		if (size == 0)
			return;
		var chunk = ensureChunk(1);
		if (size > chunk.length - currentOffset) {
			addBytes(Bytes.ofString(text));
			return;
		}
		Bytes.setString(chunk, currentOffset, text);
		currentOffset += size;
		lengths[lengths.length - 1] = currentOffset;
		totalLength += size;
	}

	/** Appends `len` bytes (defaulting to the remainder of `src`) from `src` starting at `pos`. */
	public function addBytes(src:Bytes, pos:Int = 0, ?len:Int):Void {
		var count = len ?? (src.length - pos);
		if (pos < 0 || count < 0 || count > src.length - pos)
			outsideBounds();
		if (count == 0)
			return;
		var srcPos = pos;
		var remaining = count;
		while (remaining > 0) {
			var chunk = ensureChunk(remaining);
			var available = chunk.length - currentOffset;
			var take = remaining < available ? remaining : available;
			chunk.blit(currentOffset, src, srcPos, take);
			currentOffset += take;
			lengths[lengths.length - 1] = currentOffset;
			srcPos += take;
			remaining -= take;
			totalLength += take;
		}
	}

	/**
	 * Appends the first `len` bytes of `src` (all of them by default) without copying them, unless they are few. They must
	 * never change again: the builder, and every other one they are added to, shares them.
	 */
	public function addShared(src:Bytes, ?len:Int):Void {
		var count = len ?? src.length;
		if (count < SHARED_MINIMUM) {
			addBytes(src, 0, count);
			return;
		}
		if (count > src.length)
			outsideBounds();
		// The writes after a shared segment start with a small chunk again: a full-sized one would mostly stay empty.
		current = null;
		nextChunkSize = FIRST_CHUNK_SIZE;
		chunks.push(src);
		lengths.push(count);
		totalLength += count;
	}

	/** Appends what `other` holds, sharing its segments as `addShared` does: nothing may be added to `other` afterwards. */
	public function addSegments(other:SegmentedBytes):Void {
		for (index in 0...other.chunks.length)
			addShared(other.chunks[index], other.lengths[index]);
	}

	/** The bytes of the segment at `index`, of which the first `segmentLength(index)` count: to read, never to change. */
	public function segmentBytes(index:Int):Bytes
		return chunks[index];

	/** How many bytes the segment at `index` holds. */
	public function segmentLength(index:Int):Int
		return lengths[index];

	/** Flattens all appended segments into a single newly allocated `Bytes`. */
	public function toBytes():Bytes {
		if (totalLength == 0)
			return Bytes.alloc(0);
		var result = Bytes.alloc(totalLength);
		var offset = 0;
		for (index in 0...chunks.length) {
			var used = lengths[index];
			if (used > 0) {
				result.blit(offset, chunks[index], 0, used);
				offset += used;
			}
		}
		return result;
	}

	/** Whether `other` holds the same bytes, however either is divided into segments. */
	public function sameBytes(other:SegmentedBytes):Bool {
		if (totalLength != other.totalLength)
			return false;
		var left = 0, leftOffset = 0, right = 0, rightOffset = 0, rest = totalLength;
		while (rest > 0) {
			while (leftOffset == lengths[left]) {
				left++;
				leftOffset = 0;
			}
			while (rightOffset == other.lengths[right]) {
				right++;
				rightOffset = 0;
			}
			var leftBytes = chunks[left],
				rightBytes = other.chunks[right],
				leftRest = lengths[left] - leftOffset,
				rightRest = other.lengths[right] - rightOffset,
				count = leftRest < rightRest ? leftRest : rightRest;
			// A segment both hold, such as a part neither had to make again, needs no comparison.
			if (leftBytes != rightBytes || leftOffset != rightOffset)
				for (offset in 0...count)
					if (leftBytes.get(leftOffset + offset) != rightBytes.get(rightOffset + offset))
						return false;
			leftOffset += count;
			rightOffset += count;
			rest -= count;
		}
		return true;
	}

	/** Resets the builder to empty, releasing all segments. */
	public function clear():Void {
		chunks = [];
		lengths = [];
		current = null;
		currentOffset = 0;
		totalLength = 0;
		nextChunkSize = FIRST_CHUNK_SIZE;
	}

	function ensureChunk(hint:Int):Bytes {
		var chunk = current;
		if (chunk != null && currentOffset < chunk.length)
			return chunk;
		var size = chunkSize;
		if (size == 0) {
			size = nextChunkSize;
			if (nextChunkSize < LARGEST_CHUNK_SIZE)
				nextChunkSize *= 2;
		}
		var allocated = Bytes.alloc(hint > size ? hint : size);
		chunks.push(allocated);
		lengths.push(0);
		current = allocated;
		currentOffset = 0;
		return allocated;
	}
}

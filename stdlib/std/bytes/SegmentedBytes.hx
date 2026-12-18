package std.bytes;

import std.bytes.BytesBounds.outsideBounds;

/**
 * A chunked, zero-reallocation byte builder. Instead of growing and copying a single contiguous buffer as bytes are
 * appended, `SegmentedBytes` allocates fixed-size chunks on demand and flattens them once when `toBytes()` is called.
 * Multi-byte integers are written little-endian.
 */
class SegmentedBytes {
	static inline final DEFAULT_CHUNK_SIZE = 4096;

	final chunkSize:Int;
	var chunks:Array<Bytes> = [];
	var lengths:Array<Int> = [];
	var current:Null<Bytes> = null;
	var currentOffset = 0;
	var totalLength = 0;

	/** Total number of bytes appended so far. */
	public var length(get, never):Int;

	/** Number of allocated chunks currently held. */
	public var segmentCount(get, never):Int;

	/** Creates an empty builder whose chunks are at least `chunkSize` bytes (default 4096). */
	public function new(?chunkSize:Int) {
		var resolved = chunkSize ?? DEFAULT_CHUNK_SIZE;
		if (resolved <= 0)
			throw new Exception('SegmentedBytes chunkSize must be positive, got $resolved');
		this.chunkSize = resolved;
	}

	function get_length():Int
		return totalLength;

	function get_segmentCount():Int
		return chunks.length;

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

	/** Flattens all appended chunks into a single newly allocated `Bytes`. */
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

	/** Resets the builder to empty, releasing all chunks. */
	public function clear():Void {
		chunks = [];
		lengths = [];
		current = null;
		currentOffset = 0;
		totalLength = 0;
	}

	function ensureChunk(hint:Int):Bytes {
		var chunk = current;
		if (chunk != null && currentOffset < chunk.length)
			return chunk;
		var size = hint > chunkSize ? hint : chunkSize;
		var allocated = Bytes.alloc(size);
		chunks.push(allocated);
		lengths.push(0);
		current = allocated;
		currentOffset = 0;
		return allocated;
	}
}

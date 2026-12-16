package portable.io;

import haxe.io.Bytes;

#if haxeon
@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function stringUtf8Length(value:String):Int;

@:hlNative("haxeon_runtime", "__bytes_set_utf8")
internal extern function bytesSetUtf8(bytes:Bytes, pos:Int, value:String):Void;
#end

/**
 * Where an encoder puts bytes. Writes copy into chunks that are never reallocated, so a hundred-megabyte result costs about itself in
 * allocation instead of a doubling buffer plus a final copy. `appendShared` takes a whole `Bytes` by reference instead of copying it, for
 * data the caller guarantees is never changed afterwards (an encoding a cache keeps, a source file's contents); the result is a
 * `SegmentedBytes` that refers to such data without a copy. Integers and floats are little endian.
 */
class ByteSink {
	static inline final FIRST_CHUNK = 256;
	static inline final MAX_CHUNK = 262144;
	static inline final SHARED_MINIMUM = 4096;
	static final NONE:Bytes = Bytes.alloc(0);

	var segments:Array<Bytes> = [];
	var lengths:Array<Int> = [];
	var total = 0;
	var chunk:Bytes = NONE;
	var used = 0;
	var nextChunk:Int = FIRST_CHUNK;

	/** An empty sink. */
	public function new() {}

	/** Bytes written so far. */
	public var length(get, never):Int;

	function get_length():Int
		return total + used;

	function closeChunk():Void {
		if (used == 0)
			return;
		segments.push(chunk);
		lengths.push(used);
		total += used;
		chunk = NONE;
		used = 0;
	}

	/** Room for the next write, in a chunk allocated only when something is written to it. */
	inline function room():Void {
		if (used == chunk.length) {
			closeChunk();
			chunk = Bytes.alloc(nextChunk);
			if (nextChunk < MAX_CHUNK)
				nextChunk *= 2;
		}
	}

	/** Writes the byte `value`, its low 8 bits. */
	public function writeByte(value:Int):Void {
		room();
		chunk.set(used++, value);
	}

	/** Copies `count` bytes of `source` from `position`. */
	public function writeBytes(source:Bytes, position:Int, count:Int):Void {
		if (position < 0 || count < 0 || position + count > source.length)
			throw "ByteSink.writeBytes is outside the source";
		var remaining = count, from = position;
		while (remaining > 0) {
			room();
			var take = chunk.length - used;
			if (take > remaining)
				take = remaining;
			chunk.blit(used, source, from, take);
			used += take;
			from += take;
			remaining -= take;
		}
	}

	/** Copies all of `source`. */
	public function write(source:Bytes):Void
		writeBytes(source, 0, source.length);

	/**
	 * Appends `source` without copying it. The caller guarantees that its bytes are never changed again, because the result and
	 * every other byte string built from it share them. Short buffers are copied: a segment costs more than the copy.
	 */
	public function appendShared(source:Bytes):Void
		appendPrefix(source, source.length);

	function appendPrefix(source:Bytes, count:Int):Void {
		if (count < SHARED_MINIMUM) {
			writeBytes(source, 0, count);
			return;
		}
		closeChunk();
		// The writes after a shared segment start with a small chunk again: a full-sized one would mostly stay empty.
		nextChunk = FIRST_CHUNK;
		segments.push(source);
		lengths.push(count);
		total += count;
	}

	/** Appends the segments of `other` (shared, not copied). */
	public function appendSegments(other:SegmentedBytes):Void {
		for (index in 0...other.segmentCount)
			appendPrefix(other.segmentBytes(index), other.segmentLength(index));
	}

	/** Writes `value` as 4 bytes, little-endian. */
	public function writeInt32(value:Int):Void {
		if (chunk.length - used >= 4) {
			chunk.set(used, value & 0xFF);
			chunk.set(used + 1, (value >> 8) & 0xFF);
			chunk.set(used + 2, (value >> 16) & 0xFF);
			chunk.set(used + 3, (value >>> 24) & 0xFF);
			used += 4;
			return;
		}
		writeByte(value & 0xFF);
		writeByte((value >> 8) & 0xFF);
		writeByte((value >> 16) & 0xFF);
		writeByte((value >>> 24) & 0xFF);
	}

	/** Writes `value` as a 64-bit IEEE float, little-endian. */
	public function writeDouble(value:Float):Void {
		if (chunk.length - used >= 8) {
			chunk.setDouble(used, value);
			used += 8;
			return;
		}
		var encoded = Bytes.alloc(8);
		encoded.setDouble(0, value);
		writeBytes(encoded, 0, 8);
	}

	/** The UTF-8 bytes of `text`. */
	public function writeString(text:String):Void
		writeUtf8(text, false);

	/** A little-endian 32-bit byte count followed by the UTF-8 bytes of the string. */
	public function writeLengthPrefixedString(text:String):Void
		writeUtf8(text, true);

	function writeUtf8(text:String, prefixed:Bool):Void {
		#if haxeon
		var size = stringUtf8Length(text);
		if (prefixed)
			writeInt32(size);
		if (size == 0)
			return;
		if (used == chunk.length && size <= nextChunk)
			room();
		// The runtime writes a whole string. Let the usual segmented path handle chunk crossings.
		if (size <= chunk.length - used) {
			bytesSetUtf8(chunk, used, text);
			used += size;
		} else
			appendShared(Bytes.ofString(text));
		#else
		var bytes = Bytes.ofString(text);
		if (prefixed)
			writeInt32(bytes.length);
		write(bytes);
		#end
	}

	/** An unsigned LEB128 integer. */
	public function writeUnsignedVarint(value:Int):Void {
		var rest = value;
		while (rest >= 0x80 || rest < 0) {
			writeByte((rest & 0x7F) | 0x80);
			rest >>>= 7;
		}
		writeByte(rest);
	}

	/** A signed LEB128 integer. */
	public function writeSignedVarint(value:Int):Void {
		var rest = value, more = true;
		while (more) {
			var low = rest & 0x7F;
			rest >>= 7;
			if ((rest == 0 && (low & 0x40) == 0) || (rest == -1 && (low & 0x40) != 0))
				more = false;
			else
				low |= 0x80;
			writeByte(low);
		}
	}

	/** Everything written, as an immutable byte string. The sink can still be written to; later writes are not part of the result. */
	public function finish():SegmentedBytes {
		closeChunk();
		return total == 0 ? SegmentedBytes.EMPTY : new SegmentedBytes(segments.copy(), lengths.copy(), total);
	}

	/**
	 * Copies everything written into one contiguous `Bytes` and resets this sink for reuse, keeping its current scratch chunk so
	 * repeated encodings do not reallocate intermediate buffers.
	 */
	public function flattenAndReset():Bytes {
		var len = total + used;
		if (len == 0)
			return NONE;
		var result = Bytes.alloc(len);
		moveTo(result, 0);
		return result;
	}

	/**
	 * Copies everything written into `target` from `position`, which must have room for `length` bytes, and resets this sink as
	 * `flattenAndReset` does: for an encoder that keeps one buffer for every encoding it makes, or writes a result exactly once.
	 */
	public function moveTo(target:Bytes, position:Int):Void {
		if (position < 0 || position > target.length - (total + used))
			throw "ByteSink.moveTo is outside the target";
		var offset = position;
		for (i in 0...segments.length) {
			var segLen = lengths[i];
			target.blit(offset, segments[i], 0, segLen);
			offset += segLen;
		}
		if (used > 0)
			target.blit(offset, chunk, 0, used);
		if (segments.length > 0) {
			segments = [];
			lengths = [];
		}
		total = 0;
		used = 0;
		if (chunk.length == 0)
			nextChunk = FIRST_CHUNK;
	}

	/** Copies everything written into `target` and resets this sink for reuse, keeping its current scratch chunk. */
	public function flushTo(target:ByteSink):Void {
		for (i in 0...segments.length)
			target.writeBytes(segments[i], 0, lengths[i]);
		if (used > 0)
			target.writeBytes(chunk, 0, used);
		if (segments.length > 0) {
			segments = [];
			lengths = [];
		}
		total = 0;
		used = 0;
		if (chunk.length == 0)
			nextChunk = FIRST_CHUNK;
	}
}

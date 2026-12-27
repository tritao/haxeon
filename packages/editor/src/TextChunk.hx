package haxeon.editor;

import std.bytes.Bytes;

/**
 * One immutable rope leaf: a run of UTF-8 bytes aligned on code-point boundaries.
 *
 * Compact UTF-8 bytes are the single source of truth (no permanently retained
 * decoded `String` copy). Pure-ASCII chunks take O(1) coordinate paths; non-ASCII
 * chunks lazily build sparse offset checkpoints and line-break tables on first query.
 */
class TextChunk {
	/** Raw UTF-8 bytes for this chunk. */
	public final bytes:Bytes;

	/** Precomputed additive summary of this chunk. */
	public final summary:TextSummary;

	/** True when every byte is an ASCII code point, so byte, code-point, and UTF-16 offsets coincide. */
	public final ascii:Bool;

	var offsets:Null<ChunkLookup>;

	/** Creates a chunk over valid UTF-8 `bytes` aligned on code-point boundaries. */
	public function new(bytes:Bytes) {
		this.bytes = bytes;
		offsets = null;
		var codepoints = 0;
		var utf16 = 0;
		var newlines = 0;
		var firstLine = -1;
		var line = 0;
		var longest = 0;
		var index = 0;
		var length = bytes.length;
		while (index < length) {
			var lead = bytes.get(index);
			var step = lead < 0x80 ? 1 : lead < 0xe0 ? 2 : lead < 0xf0 ? 3 : 4;
			codepoints++;
			utf16 += step == 4 ? 2 : 1;
			if (lead == 10) {
				newlines++;
				if (firstLine < 0)
					firstLine = line;
				if (line > longest)
					longest = line;
				line = 0;
			} else {
				line++;
			}
			index += step;
		}
		if (line > longest)
			longest = line;
		ascii = codepoints == length;
		summary = TextSummary(length, codepoints, utf16, newlines, firstLine < 0 ? line : firstLine, line,
			longest);
	}

	/** Encodes `value` into a single `TextChunk`. */
	public static function ofString(value:String):TextChunk
		return TextChunk(Bytes.ofString(value));

	/** Decodes this chunk's bytes to a string on demand without retaining a duplicate copy. */
	public function toString():String
		return bytes.toString();

	/** Returns the UTF-8 byte offset of local code-point `position`. */
	public function byteOffsetOfCodepoint(position:Int):Int {
		if (ascii)
			return position;
		var table = lookup();
		var checkpoint = (position / ChunkLookup.stride).toInt();
		var offset = table.bytes[checkpoint];
		for (_ in checkpoint * ChunkLookup.stride...position)
			offset += width(offset);
		return offset;
	}

	/** Returns the UTF-16 code-unit offset of local code-point `position`. */
	public function utf16OffsetOfCodepoint(position:Int):Int {
		if (ascii)
			return position;
		var table = lookup();
		var checkpoint = (position / ChunkLookup.stride).toInt();
		var offset = table.bytes[checkpoint];
		var utf16 = table.utf16[checkpoint];
		for (_ in checkpoint * ChunkLookup.stride...position) {
			var step = width(offset);
			utf16 += step == 4 ? 2 : 1;
			offset += step;
		}
		return utf16;
	}

	/** Returns the local code-point offset for UTF-8 byte `offset`. Throws if inside a multi-byte character. */
	public function codepointOfByte(offset:Int):Int {
		if (ascii)
			return offset;
		if (offset < bytes.length && (bytes.get(offset) & 0xc0) == 0x80)
			throw Exception("UTF-8 offset is not on a code-point boundary");
		var table = lookup();
		var checkpoint = table.last(table.bytes, offset);
		var count = checkpoint * ChunkLookup.stride;
		var index = table.bytes[checkpoint];
		while (index < offset) {
			index += width(index);
			count++;
		}
		return count;
	}

	/** Returns the local code-point offset for UTF-16 `offset`. Throws if inside a surrogate pair. */
	public function codepointOfUtf16(offset:Int):Int {
		if (ascii)
			return offset;
		var table = lookup();
		var checkpoint = table.last(table.utf16, offset);
		var count = checkpoint * ChunkLookup.stride;
		var index = table.bytes[checkpoint];
		var utf16 = table.utf16[checkpoint];
		while (utf16 < offset) {
			var step = width(index);
			utf16 += step == 4 ? 2 : 1;
			index += step;
			count++;
		}
		if (utf16 != offset)
			throw Exception("UTF-16 offset is not on a code-point boundary");
		return count;
	}

	/** Returns the UTF-16 code unit at local UTF-16 `offset` (which must lie inside this chunk). */
	public function utf16UnitAt(offset:Int):Int {
		if (ascii)
			return bytes.get(offset);
		var table = lookup();
		var checkpoint = table.last(table.utf16, offset);
		var index = table.bytes[checkpoint];
		var utf16 = table.utf16[checkpoint];
		while (true) {
			var step = width(index);
			var units = step == 4 ? 2 : 1;
			if (offset < utf16 + units) {
				var value = decodeCodepointAt(index, step);
				if (units == 1)
					return value;
				value -= 0x10000;
				return offset == utf16 ? 0xd800 + (value >> 10) : 0xdc00 + (value & 0x3ff);
			}
			utf16 += units;
			index += step;
		}
	}

	/** Returns the number of U+000A line breaks strictly before local code-point `position`. */
	public function newlinesBefore(position:Int):Int {
		var breaks = lookup().newlines;
		var low = 0;
		var high = breaks.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (breaks[middle] < position)
				low = middle + 1;
			else
				high = middle;
		}
		return low;
	}

	/** Returns the local code-point offset of the `number`th (1-based) line break in this chunk. */
	public function codepointOfNewline(number:Int):Int
		return lookup().newlines[number - 1];

	/** Returns a raw UTF-8 byte subrange `start...end`. */
	public function sliceBytes(start:Int, end:Int):Bytes
		return bytes.sub(start, end - start);

	/** Decodes the UTF-8 byte subrange `start...end` to a string on demand. */
	public function sliceString(start:Int, end:Int):String
		return bytes.sub(start, end - start).toString();

	function lookup():ChunkLookup {
		var current = offsets;
		if (current == null) {
			current = ChunkLookup(bytes, ascii);
			offsets = current;
		}
		return current;
	}

	function decodeCodepointAt(index:Int, step:Int):Int {
		var lead = bytes.get(index);
		if (step == 1)
			return lead;
		var value = lead & (step == 2 ? 0x1f : step == 3 ? 0x0f : 0x07);
		for (follow in 1...step)
			value = (value << 6) | (bytes.get(index + follow) & 0x3f);
		return value;
	}

	inline function width(index:Int):Int {
		var lead = bytes.get(index);
		return lead < 0x80 ? 1 : lead < 0xe0 ? 2 : lead < 0xf0 ? 3 : 4;
	}
}

/** Sparse offset checkpoints and line-break table built lazily on first query. */
private class ChunkLookup {
	public static inline final stride:Int = 32;

	public final bytes:Array<Int> = [];
	public final utf16:Array<Int> = [];
	public final newlines:Array<Int> = [];

	public function new(data:Bytes, ascii:Bool) {
		var count = 0;
		var units = 0;
		var index = 0;
		while (index < data.length) {
			var lead = data.get(index);
			if (!ascii && count % stride == 0) {
				bytes.push(index);
				utf16.push(units);
			}
			if (lead == 10)
				newlines.push(count);
			var step = lead < 0x80 ? 1 : lead < 0xe0 ? 2 : lead < 0xf0 ? 3 : 4;
			units += step == 4 ? 2 : 1;
			index += step;
			count++;
		}
		if (!ascii && count % stride == 0) {
			bytes.push(index);
			utf16.push(units);
		}
	}

	public function last(table:Array<Int>, target:Int):Int {
		var low = 0;
		var high = table.length - 1;
		while (low < high) {
			var middle = (low + high + 1) >> 1;
			if (table[middle] <= target)
				low = middle;
			else
				high = middle - 1;
		}
		return low;
	}
}

/* Copyright (C)2005-2019 Haxe Foundation. Licensed under the MIT License; see ../../../LICENSE. */

package std.bytes;

import std.bytes.BytesBounds.outsideBounds;
import std.bytes.BytesView;
import std.bytes.Encoding;
import std.io.IoError;
import std.io.Writer;

@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function stringUtf8Length(value:String):Int;

@:hlNative("haxeon_runtime", "__bytes_set_utf8")
internal extern function bytesSetUtf8(bytes:Bytes, pos:Int, value:String):Void;

/**
 * A growing buffer of bytes to write binary data into. Numbers are little-endian.
 *
 * As in Haxe, build a `Bytes` from pieces with the `add` methods, then take it with `getBytes`. Haxe leaves using a buffer after
 * `getBytes` undefined; here the bytes taken are shared until the next change, which copies them first, so what `getBytes`
 * returned never changes and taking costs no copy.
 *
 * To encode again and again, keep one buffer: `reset()` it, write, then hand the bytes on with `writeTo` or read them with
 * `asView`. Neither copies the bytes nor gives the storage away, so once the storage has grown to the largest encoding, writing
 * allocates nothing. A part whose length goes before it is written in the same buffer: `reserve` its length, write the part, then
 * `patchInt32` the length.
 */
class BytesBuffer {
	var b:Bytes;
	var pos = 0;

	/** Whether `getBytes` handed out `b`, so it must be copied before it changes. */
	var shared = false;

	/** The number of bytes added so far. */
	public var length:Int {
		get return pos;
	}

	/** An empty buffer with room for at least `initialCapacity` bytes. */
	public function new(initialCapacity:Int = 64) {
		if (initialCapacity <= 0)
			throw Exception('BytesBuffer initial capacity must be positive, got $initialCapacity');
		b = Bytes.alloc(initialCapacity);
	}

	/**
	 * Empties the buffer, keeping its storage for reuse unless `getBytes` shared it. It ends the views `asView` made: reading one
	 * afterwards is an error where the compiler sees it (E1037), and elsewhere reads what is written next.
	 */
	@:noGc public function reset():Void
		pos = 0;

	/**
	 * Forgets what was added after the first `length` bytes, which must be added ones, keeping the storage: for a trial encoding
	 * that is taken back. It ends the views `asView` made, as `reset` does.
	 */
	public function truncate(length:Int):Void {
		if (length < 0 || length > pos)
			outsideBounds();
		pos = length;
	}

	/**
	 * Lets go of storage past `maxCapacity` bytes that the bytes added do not need, keeping those bytes: for a buffer that is kept but
	 * idle, so that one huge encoding does not hold its memory. It ends the views `asView` made, as `reset` does.
	 */
	public function trim(maxCapacity:Int = 65536):Void {
		if (maxCapacity < 0)
			throw Exception('BytesBuffer capacity must not be negative, got $maxCapacity');
		var capacity = pos > maxCapacity ? pos : maxCapacity;
		if (b.length > capacity)
			move(capacity);
	}

	/** Ensures room for `count` more bytes without advancing `length`. */
	public function ensure(count:Int):Void {
		if (count < 0)
			throw Exception('BytesBuffer count must not be negative, got $count');
		room(count);
	}

	/**
	 * Reserves `count` bytes, advances `length` by `count`, and returns the starting offset, for `patchInt32` or `patchByte` to
	 * write there later. Until then the bytes hold anything, what a use before `reset` wrote included.
	 */
	public function reserve(count:Int):Int {
		if (count < 0)
			throw Exception('BytesBuffer count must not be negative, got $count');
		room(count);
		var offset = pos;
		pos += count;
		return offset;
	}

	/** The storage, writable, with room for `extra` more bytes. */
	inline function room(extra:Int):Bytes
		return extra <= b.length - pos && !shared ? b : grow(b, extra);

	/** New storage with room for `extra` more bytes, holding what was added. */
	function grow(bytes:Bytes, extra:Int):Bytes {
		if (extra < 0 || extra > 0x7fffffff - pos)
			throw Exception("BytesBuffer capacity overflow");
		var needed = pos + extra;
		var capacity = bytes.length < 64 ? 64 : bytes.length;
		while (capacity < needed) {
			if (capacity > 0x3fffffff) {
				capacity = needed;
				break;
			}
			capacity *= 2;
		}
		return move(capacity);
	}

	/** New storage of `capacity` bytes, which is enough, holding what was added. */
	function move(capacity:Int):Bytes {
		var moved = Bytes.alloc(capacity);
		moved.blit(0, b, 0, pos);
		b = moved;
		shared = false;
		return moved;
	}

	/** Adds the byte `byte`, its low 8 bits. */
	public inline function addByte(byte:Int):Void
		room(1).set(pos++, byte);

	/** Adds all of `src`. */
	public function add(src:Bytes):Void
		addBytes(src, 0, src.length);

	/** Adds `v` in `encoding`: UTF-8 by default, or its UTF-16 code units (`Bytes.ofString`). */
	public function addString(v:String, encoding:Encoding = Utf8):Void {
		if (encoding != Utf8) {
			add(Bytes.ofString(v, encoding));
			return;
		}
		var size = stringUtf8Length(v);
		bytesSetUtf8(room(size), pos, v);
		pos += size;
	}

	/** Adds `v` as 2 bytes, little-endian, using its low 16 bits. */
	public inline function addUInt16(v:Int):Void {
		var dst = room(2);
		dst.set(pos, v & 0xFF);
		dst.set(pos + 1, (v >>> 8) & 0xFF);
		pos += 2;
	}

	/** Adds `v` as 4 bytes, little-endian. */
	public inline function addInt32(v:Int):Void {
		room(4).setInt32(pos, v);
		pos += 4;
	}

	/** Adds `v` as 8 bytes, little-endian. */
	public function addInt64(v:Int64):Void {
		var dst = room(8);
		dst.setInt32(pos, v.toInt());
		dst.setInt32(pos + 4, (v >> 32).toInt());
		pos += 8;
	}

	/** Adds `v` as a 32-bit IEEE float, little-endian. */
	public function addFloat(v:Float):Void {
		room(4).setFloat(pos, v);
		pos += 4;
	}

	/** Adds `v` as a 64-bit IEEE float, little-endian. */
	public function addDouble(v:Float):Void {
		room(8).setDouble(pos, v);
		pos += 8;
	}

	/** Adds `len` bytes of `src` from `pos`; throws when they are not all in `src`. */
	public function addBytes(src:Bytes, pos:Int, len:Int):Void {
		// `len > length - pos` rather than `pos + len > length`, which overflows for a large len.
		if (pos < 0 || len < 0 || len > src.length - pos)
			outsideBounds();
		room(len).blit(this.pos, src, pos, len);
		this.pos += len;
	}

	/** Writes the byte `v`, its low 8 bits, as `addByte` does. */
	public inline function writeByte(v:Int):Void
		addByte(v);

	/** Writes `v` as 2 bytes, using its low 16 bits. */
	public inline function writeUInt16(v:Int):Void
		addUInt16(v);

	/** Writes `v` as 4 bytes. */
	public inline function writeInt32(v:Int):Void
		addInt32(v);

	/** Writes the 32 bits of `v`, an unsigned number held in an `Int`, as 4 bytes: those `writeInt32` writes. */
	public inline function writeUInt32(v:Int):Void
		addInt32(v);

	/** Writes `v` as 8 bytes. */
	public inline function writeInt64(v:Int64):Void
		addInt64(v);

	/** Writes `v` as a 32-bit IEEE float. */
	public inline function writeFloat(v:Float32):Void
		addFloat(v);

	/** Writes `v` as a 64-bit IEEE float. */
	public inline function writeDouble(v:Float):Void
		addDouble(v);

	/** Writes the 32 bits of `v`, taken as unsigned, in LEB128: seven bits a byte from the lowest, 1 to 5 bytes. */
	public function writeVarUInt(v:Int):Void {
		var dst = room(5), at = pos, rest = v;
		while (rest & ~0x7F != 0) {
			dst.set(at++, rest & 0x7F | 0x80);
			rest >>>= 7;
		}
		dst.set(at++, rest);
		pos = at;
	}

	/** Writes `v` in signed LEB128: seven bits a byte from the lowest, until the rest is the last one's sign, 1 to 5 bytes. */
	public function writeVarInt(v:Int):Void {
		var dst = room(5), at = pos, rest = v;
		while (rest < -64 || rest > 63) {
			dst.set(at++, rest & 0x7F | 0x80);
			rest >>= 7;
		}
		dst.set(at++, rest & 0x7F);
		pos = at;
	}

	/**
	 * Puts the number of bytes from `start` to the end before them, in unsigned LEB128 as `writeVarUInt` writes it: a part is
	 * written in place, from what `length` was, and moves by the few bytes its size takes. Parts nest. For a size of a fixed
	 * width, `reserve` it and `patchInt32` it, which moves nothing.
	 */
	public function insertSize(start:Int):Void {
		if (start < 0 || start > pos)
			outsideBounds();
		var size = pos - start, width = 1;
		while (width < 5 && size >>> (7 * width) != 0)
			width++;
		var dst = room(5), end = pos + width;
		dst.blit(start + width, dst, start, size);
		pos = start;
		writeVarUInt(size);
		pos = end;
	}

	/** Writes `s` in UTF-8, without its length and without making its bytes first. */
	public inline function writeUtf8(s:String):Void
		addString(s);

	/** Writes the bytes of `view`, which may be of this buffer. */
	public function writeView(view:BytesView):Void {
		var count = view.length;
		view.copyTo(0, room(count), pos, count);
		pos += count;
	}

	/** Changes the byte at `offset`, which must be one already added, to the low 8 bits of `value`. */
	public function patchByte(offset:Int, value:Int):Void
		patched(offset, 1).set(offset, value);

	/** Changes the 4 bytes from `offset`, which must be ones already added, to `value`, such as a length `reserve` left room for. */
	public function patchInt32(offset:Int, value:Int):Void
		patched(offset, 4).setInt32(offset, value);

	/** The storage, writable, once the `count` bytes at `offset` are known to be added ones; throws when they are not. */
	inline function patched(offset:Int, count:Int):Bytes {
		if (offset < 0 || offset > pos - count)
			outsideBounds();
		return room(0);
	}

	/**
	 * The bytes added so far, to read where they lie. Whatever changes the buffer ends its views: each `add`, `write`, `patch`,
	 * `reserve`, `ensure`, `reset` and `trim`, as it may move the storage and leave a view with the old. Reading one afterwards is an
	 * error where the compiler sees it (E1037), so make the view once the writing is done.
	 */
	@:noGc public function asView():BytesView
		return BytesView(b, 0, pos);

	/** Writes the bytes added so far to `output`, straight from the storage, and keeps them. */
	public function writeTo(output:Writer):Result<Void, IoError>
		return output.write(b, 0, pos);

	/** The backing storage (valid up to `length`), without copying or marking it shared. */
	public inline function rawBytes():Bytes
		return b;

	/**
	 * A copy of the bytes added so far, in storage of exactly their size, and empties the buffer, keeping its own storage: for
	 * results that are kept, made one after another in one buffer.
	 */
	public function takeBytes():Bytes {
		var taken = b.sub(0, pos);
		pos = 0;
		return taken;
	}

	/** The bytes added so far, without copying them. */
	public function getBytes():Bytes {
		shared = true;
		return Bytes.view(b, 0, pos);
	}
}

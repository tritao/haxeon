/* Copyright (C)2005-2019 Haxe Foundation. Licensed under the MIT License; see ../../../LICENSE. */

package std.bytes;

import std.bytes.BytesBounds.outsideBounds;
import std.bytes.Encoding;

@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function stringUtf8Length(value:String):Int;

@:hlNative("haxeon_runtime", "__bytes_set_utf8")
internal extern function bytesSetUtf8(bytes:Bytes, pos:Int, value:String):Void;

/**
 * An append-only buffer of bytes, as in Haxe: build a `Bytes` from pieces, then take it with `getBytes`. Numbers are added
 * little-endian. Haxe leaves using a buffer after `getBytes` undefined; here the bytes taken are shared until the next
 * addition, which copies them first, so what `getBytes` returned never changes and taking costs no copy.
 */
class BytesBuffer {
	var b:Bytes;
	var pos = 0;

	/** Whether `getBytes` handed out `b`, so it must be copied before it changes. */
	var shared = false;

	/** The number of bytes added so far. */
	public var length(get, never):Int;

	/** An empty buffer with room for at least `initialCapacity` bytes. */
	public function new(initialCapacity:Int = 64) {
		if (initialCapacity <= 0)
			throw new Exception('BytesBuffer initial capacity must be positive, got $initialCapacity');
		b = Bytes.alloc(initialCapacity);
	}

	function get_length():Int
		return pos;

	/** Empties the buffer, keeping its storage for reuse unless `getBytes` shared it. */
	public function reset():Void
		pos = 0;

	/** Ensures room for `count` more bytes without advancing `length`. */
	public function ensure(count:Int):Void {
		if (count < 0)
			throw new Exception('BytesBuffer count must not be negative, got $count');
		room(count);
	}

	/** Reserves `count` bytes, advances `length` by `count`, and returns the starting offset. */
	public function reserve(count:Int):Int {
		if (count < 0)
			throw new Exception('BytesBuffer count must not be negative, got $count');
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
			throw new Exception("BytesBuffer capacity overflow");
		shared = false;
		var needed = pos + extra;
		var capacity = bytes.length < 64 ? 64 : bytes.length;
		while (capacity < needed) {
			if (capacity > 0x3fffffff) {
				capacity = needed;
				break;
			}
			capacity *= 2;
		}
		var grown = Bytes.alloc(capacity);
		grown.blit(0, bytes, 0, pos);
		b = grown;
		return grown;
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

	/** The backing storage (valid up to `length`), without copying or marking it shared. */
	public inline function rawBytes():Bytes
		return b;

	/** The bytes added so far, without copying them. */
	public function getBytes():Bytes {
		shared = true;
		return Bytes.view(b, 0, pos);
	}
}

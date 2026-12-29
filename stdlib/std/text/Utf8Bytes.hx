package std.text;

import std.text.Storage;

/**
	The UTF-8 bytes of a text, read in place: what `text.utf8Bytes()` answers, for what counts in bytes: scanners, interners,
	paths, and the formats that are bytes (hexadecimal, Base64, percent-encoding). Text is stored as UTF-8 on every target
	(ADR 0012) and this is the `String` itself, so making and reading one copies nothing and allocates nothing: only the
	methods that answer a part of the text make a `String`.

	Offsets count bytes. One that cuts the text stands between two code points, as `isBoundary` tells.
 **/
abstract Utf8Bytes(String) {
	internal inline function new(text:String)
		this = text;

	/** The text whose bytes these are. */
	public var text(get, never):String;

	@:noGc inline function get_text():String
		return this;

	/** How many bytes the text takes. */
	public var length(get, never):Int;

	@:noGc inline function get_length():Int
		return Storage.byteLength(this);

	/** The byte at `offset`, from 0 to `length - 1`; throws outside them. */
	@:noGc public inline function get(offset:Int):Int {
		if (offset < 0 || offset >= Storage.byteLength(this))
			outsideBytes(offset, Storage.byteLength(this));
		return Storage.byteAt(this, offset);
	}

	/**
		The code point that starts at byte `offset`, from 0 to `length - 1`; throws outside them. A byte that starts no UTF-8
		sequence stands for itself.
	 **/
	public inline function codePointAt(offset:Int):Int {
		if (offset < 0 || offset >= Storage.byteLength(this))
			outsideBytes(offset, Storage.byteLength(this));
		return Storage.codePointAt(this, offset);
	}

	/** The offset after the code point that starts at byte `offset`, from 0 to `length - 1`; throws outside them. */
	@:noGc public inline function offsetAfter(offset:Int):Int {
		if (offset < 0 || offset >= Storage.byteLength(this))
			outsideBytes(offset, Storage.byteLength(this));
		return Storage.next(this, offset);
	}

	/** Whether a code point starts at byte `offset`, or the text ends there; false outside the text. */
	@:noGc public inline function isBoundary(offset:Int):Bool
		return Storage.isBoundary(this, offset);

	/**
		The index in `text` of the code point that starts at byte `offset`, or its end at `length`: where a codec that read
		the bytes says something is. Throws when no code point starts there.
	 **/
	@:noGc public function textIndex(offset:Int):TextIndex {
		if (!Storage.isBoundary(this, offset))
			noCodePoint(offset);
		return TextIndex(offset);
	}

	/** Whether the bytes of `literal` are at byte `offset`; false where they do not fit in the text. */
	@:noGc public function startsAt(offset:Int, literal:String):Bool {
		var length = Storage.byteLength(literal);
		return offset >= 0 && offset <= Storage.byteLength(this) - length && Storage.matchesAt(this, literal, offset,
			length);
	}

	/** The byte offset where `needle` first starts at byte `from` or after it; -1 when it does not. */
	@:noGc public function indexOf(needle:String, from:Int = 0):Int
		return Storage.find(this, needle, from < 0 ? 0 : from);

	/** The byte offset where the last `needle` starts; -1 when there is none. */
	@:noGc public function lastIndexOf(needle:String):Int
		return Storage.findLast(this, needle, Storage.byteLength(this));

	/**
		The text from byte `start` to byte `end`. Throws unless both stand between code points of the text, `start` not after
		`end`.
	 **/
	inline public function slice(start:Int, end:Int):String {
		if (start > end || !Storage.isBoundary(this, start) || !Storage.isBoundary(this, end))
			badSlice(start, end);
		return start == 0 && end == Storage.byteLength(this) ? this : Storage.slice(this, start, end);
	}

	/**
		The first `bytes` bytes: the whole text when it has no more. A negative count, and one that ends inside a code point,
		throw.
	 **/
	public inline function take(bytes:Int):String
		return bytes >= Storage.byteLength(this) ? this : slice(0, bytes);

	/**
		The text after its first `bytes` bytes: empty when it has no more. A negative count, and one that ends inside a code
		point, throw.
	 **/
	public inline function drop(bytes:Int):String {
		var length = Storage.byteLength(this);
		return bytes >= length ? "" : slice(bytes, length);
	}
}

@:noReturn @:noGc internal function outsideBytes(offset:Int, length:Int):Void
	throw Exception('byte $offset is outside the $length bytes');

@:noReturn @:noGc internal function noCodePoint(offset:Int):Void
	throw Exception('no code point of the text starts at byte $offset');

@:noReturn @:noGc internal function badSlice(start:Int, end:Int):Void
	throw Exception('bytes $start to $end are not a part of the text between code points');

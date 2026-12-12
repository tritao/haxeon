package std.text;

import std.text.Storage;

/**
	The UTF-8 bytes of a text, read in place: what `text.utf8Bytes()` answers, for the formats that are bytes (hexadecimal,
	Base64, percent-encoding). Text is stored as UTF-8 on every target (ADR 0012), so reading it copies nothing.
**/
class Utf8Bytes {
	/** The text whose bytes these are. */
	public final text:String;

	/** How many bytes the text takes. */
	public final length:Int;

	internal function new(text:String) {
		this.text = text;
		length = Storage.byteLength(text);
	}

	/** The byte at `offset`, from 0 to `length - 1`; throws outside them. */
	public function get(offset:Int):Int {
		if (offset < 0 || offset >= length)
			throw new Exception('byte $offset is outside the $length bytes');
		return Storage.byteAt(text, offset);
	}

	/**
		The index in `text` of the code point that starts at byte `offset`, or its end at `length`: where a codec that read
		the bytes says something is. Throws when no code point starts there.
	**/
	public function textIndex(offset:Int):TextIndex {
		if (offset < 0 || offset > length || !Storage.isBoundary(text, offset))
			throw new Exception('no code point of the text starts at byte $offset');
		return new TextIndex(offset);
	}
}

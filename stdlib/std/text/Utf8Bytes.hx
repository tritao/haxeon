package std.text;

import std.text.Storage;

/**
	The UTF-8 bytes of a text, read in place: what `text.utf8Bytes()` answers, for the formats that are bytes (hexadecimal,
	Base64, percent-encoding). Where text is stored as UTF-8 (Wasm) reading it copies nothing; HashLink stores UTF-16 until ADR
	0012's step 4, and holds the bytes once.
**/
class Utf8Bytes {
	/** The text whose bytes these are. */
	public final text:String;

	/** How many bytes the text takes. */
	public final length:Int;

	#if !wasm
	final bytes:std.bytes.Bytes;
	#end

	internal function new(text:String) {
		this.text = text;
		#if wasm
		length = Storage.byteLength(text);
		#else
		bytes = std.bytes.Bytes.ofString(text);
		length = bytes.length;
		#end
	}

	/** The byte at `offset`, from 0 to `length - 1`; throws outside them. */
	public function get(offset:Int):Int {
		if (offset < 0 || offset >= length)
			throw new Exception('Utf8Bytes.get: $offset is outside the $length bytes');
		#if wasm
		return Storage.byteAt(text, offset);
		#else
		return bytes.get(offset);
		#end
	}

	/**
		The index in `text` of the code point that starts at byte `offset`, or its end at `length`: where a codec that read
		the bytes says something is. Throws when no code point starts there.
	**/
	public function textIndex(offset:Int):TextIndex {
		#if wasm
		if (offset < 0 || offset > length || !Storage.isBoundary(text, offset))
			throw new Exception('Utf8Bytes.textIndex: no code point of the text starts at byte $offset');
		return new TextIndex(offset);
		#else
		var at = 0, units = 0;
		for (code in text.codePoints()) {
			if (at == offset)
				return new TextIndex(units);
			at += code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;
			units += code < 0x10000 ? 1 : 2;
		}
		if (at == offset)
			return new TextIndex(units);
		throw new Exception('Utf8Bytes.textIndex: no code point of the text starts at byte $offset');
		#end
	}
}

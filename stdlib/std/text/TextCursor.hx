package std.text;

import std.text.Storage;

/**
	A reading position in one text that moves forward a code point at a time: what a parser of a small grammar (a path, a
	number, a date) reads its text with, so it never counts code units. What it cuts out is always whole code points, and ASCII
	text costs a step per byte.

	```haxe
	var cursor = new TextCursor("key=value");
	var start = cursor.index();
	cursor.skipWhile(code -> code != "=".code);
	var key = cursor.sliceFrom(start); // "key"
	cursor.skip("=".code);
	```
**/
class TextCursor {
	/** The text read. */
	public final text:String;

	var offset:Int;
	final end:Int;

	/** A cursor at `from` in `text`, or at its start. Throws when `from` is not between two code points of `text`. */
	public function new(text:String, ?from:TextIndex) {
		this.text = text;
		end = Storage.end(text);
		offset = from == null ? 0 : from.offset();
		if (offset < 0 || offset > end || !Storage.isBoundary(text, offset))
			throw new Exception("TextCursor: the index is not a position in this text");
	}

	/** Where the cursor is. */
	public inline function index():TextIndex
		return new TextIndex(offset);

	/** Whether every code point has been read. */
	public inline function atEnd():Bool
		return offset >= end;

	/** The code point at the cursor, or -1 at the end; the cursor stays. */
	public function peek():Int
		return offset >= end ? -1 : Storage.codePointAt(text, offset);

	/** The code point at the cursor, or -1 at the end; the cursor moves past it. */
	public function advance():Int {
		if (offset >= end)
			return -1;
		var code = Storage.codePointAt(text, offset);
		offset += Storage.width(code);
		return code;
	}

	/** Whether the code point at the cursor is `code`; the cursor moves past it when it is. */
	public function skip(code:Int):Bool {
		if (offset >= end || Storage.codePointAt(text, offset) != code)
			return false;
		// The code point read is `code`, so its width is the one stored.
		offset += Storage.width(code);
		return true;
	}

	/** Whether the text at the cursor starts with `literal`; the cursor moves past it when it does. */
	public function skipText(literal:String):Bool {
		var length = Storage.end(literal);
		if (offset + length > end || !Storage.matchesAt(text, literal, offset, length))
			return false;
		offset += length;
		return true;
	}

	/** Moves past the code points `accepts` accepts, up to the first it does not. */
	public function skipWhile(accepts:Int->Bool):Void {
		while (offset < end) {
			var code = Storage.codePointAt(text, offset);
			if (!accepts(code))
				return;
			offset += Storage.width(code);
		}
	}

	/** The text from `start`, an index this cursor was at, to the cursor. Throws when `start` is after the cursor. */
	public function sliceFrom(start:TextIndex):String {
		if (start.offset() > offset)
			throw new Exception("TextCursor.sliceFrom: the start is after the cursor");
		return Storage.slice(text, start.offset(), offset);
	}
}

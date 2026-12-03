package std.text;

import std.text.Storage;
import std.text.unicode.Graphemes;

// The iterators `String`'s methods give (`text.codePoints()` and the like). Each is a class of its own rather than a
// structure of closures: it is one small object, read through direct calls, where a structure is an object, two closures and
// the cells they share, read through dynamic ones.

/** The code points of a text, in order: what `text.codePoints()` gives. */
class CodePointIterator {
	final text:String;
	final end:Int;
	var offset:Int = 0;

	internal function new(text:String) {
		this.text = text;
		end = Storage.end(text);
	}

	/** Whether `next()` has a value to give. */
	public inline function hasNext():Bool
		return offset < end;

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():Int {
		var code = Storage.codePointAt(text, offset);
		offset = Storage.next(text, offset);
		return code;
	}
}

/** The UTF-16 code units of a text, in order, a code point above 0xFFFF as its two surrogates: `text.utf16Units()`. */
class Utf16UnitIterator {
	final text:String;
	final end:Int;
	var offset:Int = 0;
	/** The low surrogate still to give, or -1. */
	var low:Int = -1;

	internal function new(text:String) {
		this.text = text;
		end = Storage.end(text);
	}

	/** Whether `next()` has a value to give. */
	public inline function hasNext():Bool
		return low >= 0 || offset < end;

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():Int {
		var unit = low;
		if (unit >= 0) {
			low = -1;
			return unit;
		}
		var code = Storage.codePointAt(text, offset);
		offset = Storage.next(text, offset);
		if (code < 0x10000)
			return code;
		low = 0xDC00 | ((code - 0x10000) & 0x3FF);
		return 0xD800 | ((code - 0x10000) >> 10);
	}
}

/** The index where each code point of a text starts, in order: `text.indices()`. */
class TextIndexIterator {
	final text:String;
	final end:Int;
	var offset:Int = 0;

	internal function new(text:String) {
		this.text = text;
		end = Storage.end(text);
	}

	/** Whether `next()` has a value to give. */
	public inline function hasNext():Bool
		return offset < end;

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():TextIndex {
		var index = new TextIndex(offset);
		offset = Storage.next(text, offset);
		return index;
	}
}

/** The user-perceived characters of a text (UAX #29 extended grapheme clusters), each as the text it spans: `text.graphemes()`. */
class GraphemeIterator {
	final text:String;
	final end:Int;
	var offset:Int = 0;

	internal function new(text:String) {
		this.text = text;
		end = Storage.end(text);
	}

	/** Whether `next()` has a value to give. */
	public inline function hasNext():Bool
		return offset < end;

	/** The next value; call it only after `hasNext()` answered true. */
	public function next():String {
		var start = offset;
		offset = Graphemes.clusterEnd(text, offset);
		return Storage.slice(text, start, offset);
	}
}

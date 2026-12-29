package compiler.core;

import std.text.Storage;

// Text read and cut at UTF-8 byte offsets, for the compiler's scanners, through `std.text.Storage`. `text.utf8Bytes()`
// makes an object per call, which the interner and the path scanners cannot pay; these allocate nothing but the slice.
// Offsets come with `text.byteLength()`, and ASCII bytes are never part of a longer character, so an offset beside one is
// between code points.

/** The byte at `offset`, which is inside `text`. */
inline function at(text:String, offset:Int):Int
	return Storage.byteAt(text, offset);

/** The text from byte `start` to byte `end`, both between code points. */
inline function slice(text:String, start:Int, end:Int):String
	return Storage.slice(text, start, end);

/** Whether the bytes of `literal` are at byte `offset` of `text`. */
function startsAt(text:String, offset:Int, literal:String):Bool {
	var length = literal.byteLength();
	return offset >= 0 && offset <= text.byteLength() - length && Storage.matchesAt(text, literal, offset, length);
}

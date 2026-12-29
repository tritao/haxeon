package std.text;

// Reading a String at its storage offsets, which are what a `TextIndex` holds (ADR 0012): bytes of UTF-8 on every
// target. Every offset given is at a code point boundary, as `isBoundary` checks. A byte that starts no UTF-8 sequence
// stands for itself.
@:hlNative("haxeon_runtime", "__string_byte_at") @:noGc
internal extern function byteAt(text:String, offset:Int):Int;

@:hlNative("haxeon_runtime", "__string_byte_slice")
internal extern function byteSlice(text:String, start:Int, end:Int):String;

@:hlNative("haxeon_runtime", "__string_utf8_length") @:noGc
internal extern function utf8Length(text:String):Int;

/** The storage offset where `text` ends. */
@:noGc internal inline function end(text:String):Int
	return utf8Length(text);

/** The code point that starts at `offset`, which is before the end of `text`. */
internal function codePointAt(text:String, offset:Int):Int {
	var lead = byteAt(text, offset), width = sequenceWidth(lead);
	if (width == 1 || offset + width > end(text))
		return lead;
	var code = lead & (0xFF >> (width + 1));
	for (at in offset + 1...offset + width)
		code = (code << 6) | (byteAt(text, at) & 0x3F);
	return code;
}

/** The offset after the code point that starts at `offset`. */
@:noGc internal function next(text:String, offset:Int):Int {
	var width = sequenceWidth(byteAt(text, offset));
	return offset + width > end(text) ? offset + 1 : offset + width;
}

/** How much storage the code point `code` takes, as `codePointAt` read it: its UTF-8 bytes. */
internal inline function width(code:Int):Int
	return code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;

/** Whether `text` is ASCII, read byte by byte. */
internal function isAscii(text:String):Bool {
	for (offset in 0...end(text))
		if (byteAt(text, offset) >= 0x80)
			return false;
	return true;
}

/**
	Whether `text` is ASCII, for the UTF-16 offsets Haxe's API counts: its count of units, which a compatible program keeps,
	is its byte count exactly when it is.
 **/
internal inline function unitsAreBytes(text:String):Bool
	return utf8Length(text) == text.length;

/** The offset of the code point that ends at `offset`, which is after the start of `text`. */
internal function previous(text:String, offset:Int):Int {
	var at = offset - 1;
	while (at > 0 && offset - at < 4 && isContinuation(byteAt(text, at)))
		at--;
	return at;
}

/** Whether `offset` is in `text` and not inside a code point. */
@:noGc internal function isBoundary(text:String, offset:Int):Bool
	return offset >= 0 && offset <= end(text) && (offset == end(text) || !isContinuation(byteAt(text, offset)));

/** The text from `start` to `end`. */
internal function slice(text:String, start:Int, end:Int):String
	return byteSlice(text, start, end);

/** Where `needle` first starts at `from` or after it; -1 when it does not. */
@:noGc internal function find(text:String, needle:String, from:Int):Int {
	var length = end(needle), last = end(text) - length;
	var at = from;
	while (at <= last) {
		if (matchesAt(text, needle, at, length))
			return at;
		at++;
	}
	return -1;
}

/** Where the last `needle` that ends at `before` or earlier starts; -1 when there is none. */
@:noGc internal function findLast(text:String, needle:String, before:Int):Int {
	var length = end(needle), at = before - length;
	while (at >= 0) {
		if (matchesAt(text, needle, at, length))
			return at;
		at--;
	}
	return -1;
}

/** How many bytes `text` takes as UTF-8. */
@:noGc internal inline function byteLength(text:String):Int
	return utf8Length(text);

@:noGc internal function matchesAt(text:String, needle:String, at:Int, length:Int):Bool {
	for (index in 0...length)
		if (byteAt(text, at + index) != byteAt(needle, index))
			return false;
	return true;
}

/** How many bytes the sequence that `lead` starts takes; 1 for a byte that starts none. */
@:noGc internal function sequenceWidth(lead:Int):Int
	return lead < 0xC0 ? 1 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : lead < 0xF8 ? 4 : 1;

@:noGc internal function isContinuation(byte:Int):Bool
	return byte & 0xC0 == 0x80;
/**
	The storage offset `units` UTF-16 units into `text`, counting on from `fromUnits` units at `fromOffset`, an earlier
	pair: the Haxe API counts in units, and counting on from the last pair keeps a scan forward linear. In an ASCII text, and
	for the text's end, nothing is counted.
 **/
internal function offsetOfUnits(text:String, units:Int, fromUnits:Int, fromOffset:Int):Int {
	var count = fromUnits, offset = fromOffset, end = end(text);
	if (units >= text.length)
		return end;
	if (unitsAreBytes(text))
		return units;
	while (count < units && offset < end) {
		count += codePointAt(text, offset) >= 0x10000 ? 2 : 1;
		offset = next(text, offset);
	}
	return offset;
}

/** How many UTF-16 units come before the storage offset `offset` in `text`, counting on from an earlier pair. */
internal function unitsOfOffset(text:String, offset:Int, fromUnits:Int, fromOffset:Int):Int {
	if (unitsAreBytes(text))
		return offset;
	var count = fromUnits, at = fromOffset;
	while (at < offset) {
		count += codePointAt(text, at) >= 0x10000 ? 2 : 1;
		at = next(text, at);
	}
	return count;
}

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

// The searches are the runtime's `memchr` and `memcmp`, and on Wasm, which has neither, loops over the bytes. A `from`
// below 0 counts as 0, a `before` past the end of the text as its end.
#if wasm
/** Where `needle` first starts at `from` or after it; -1 when it does not. */
@:noGc internal function find(text:String, needle:String, from:Int):Int {
	var length = end(needle), last = end(text) - length;
	var at = from < 0 ? 0 : from;
	while (at <= last) {
		if (matchesAt(text, needle, at, length))
			return at;
		at++;
	}
	return -1;
}

/** Where the last `needle` that ends at `before` or earlier starts; -1 when there is none. */
@:noGc internal function findLast(text:String, needle:String, before:Int):Int {
	var length = end(needle), textEnd = end(text), at = (before > textEnd ? textEnd : before) - length;
	while (at >= 0) {
		if (matchesAt(text, needle, at, length))
			return at;
		at--;
	}
	return -1;
}

/** Whether the first `length` bytes of `needle`, which has them, are at `at` in `text`, which has room for them. */
@:noGc internal function matchesAt(text:String, needle:String, at:Int, length:Int):Bool {
	for (index in 0...length)
		if (byteAt(text, at + index) != byteAt(needle, index))
			return false;
	return true;
}
#else
/** Where `needle` first starts at `from` or after it; -1 when it does not. */
@:hlNative("haxeon_runtime", "__string_byte_find") @:noGc
internal extern function find(text:String, needle:String, from:Int):Int;

/** Where the last `needle` that ends at `before` or earlier starts; -1 when there is none. */
@:hlNative("haxeon_runtime", "__string_byte_find_last") @:noGc
internal extern function findLast(text:String, needle:String, before:Int):Int;

/** Whether the first `length` bytes of `needle`, which has them, are at `at` in `text`, which has room for them. */
@:hlNative("haxeon_runtime", "__string_byte_matches_at") @:noGc
internal extern function matchesAt(text:String, needle:String, at:Int, length:Int):Bool;
#end

/** How many bytes `text` takes as UTF-8. */
@:noGc internal inline function byteLength(text:String):Int
	return utf8Length(text);

/** How many bytes the sequence that `lead` starts takes; 1 for a byte that starts none. */
@:noGc internal function sequenceWidth(lead:Int):Int
	return lead < 0xC0 ? 1 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : lead < 0xF8 ? 4 : 1;

@:noGc internal function isContinuation(byte:Int):Bool
	return byte & 0xC0 == 0x80;

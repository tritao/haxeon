package std.builtin;

import std.text.Storage;
import std.text.TextIndex;

/*
 * The scanning `Int.parse`, `Int64.parse` and `Float.parse` share (ADR 0007 section 26). A parse reads its text by offset
 * (`Storage`), not with a `TextCursor`: a number's grammar is ASCII, and a parse that makes no cursor allocates nothing.
 */

/** The code point at `offset` in `text`, whose end is `end`, or -1 at the end. */
internal inline function codeAt(text:String, offset:Int, end:Int):Int
	return offset < end ? Storage.codePointAt(text, offset) : -1;

/** The offset past the `+` or `-` at `offset`, or `offset` when there is neither. */
internal function afterSign(text:String, offset:Int, end:Int):Int {
	var code = codeAt(text, offset, end);
	return code == "+".code || code == "-".code ? offset + 1 : offset;
}

/** The offset past the decimal digits from `offset`. */
internal function skipDigits(text:String, offset:Int, end:Int):Int {
	while (isDigit(codeAt(text, offset, end)))
		offset++;
	return offset;
}

/** Whether the text from `offset` to its end is `word`, lowercase ASCII letters, in any case. */
internal function isWordAt(text:String, offset:Int, end:Int, word:String):Bool {
	var length = Storage.end(word);
	if (end - offset != length)
		return false;
	// Setting bit 5 lowercases an ASCII letter and leaves every other code point unequal to one.
	for (index in 0...length)
		if ((Storage.codePointAt(text, offset + index) | 0x20) != Storage.codePointAt(word, index))
			return false;
	return true;
}

/** Where a number that stopped at `offset` failed: there, or its last character when the text ran out. */
internal function failure(text:String, offset:Int, end:Int):TextIndex
	return offset >= end ? text.indexBefore(text.endIndex()) : new TextIndex(offset);

internal function isDigit(code:Int):Bool
	return code >= "0".code && code <= "9".code;

/** The value of the digit or letter `code` as a digit (`a` and `A` are 10), or 36 when it is neither. */
internal function digitValue(code:Int):Int
	return code >= "0".code && code <= "9".code ? code - "0".code : code >= "a".code
		&& code <= "z".code ? code - "a".code
		+ 10 : code >= "A".code && code <= "Z".code ? code - "A".code + 10 : 36;

/** Throws unless `radix` is a base a parse reads, 2 to 36. */
internal function checkRadix(radix:Int):Void {
	if (radix < 2 || radix > 36)
		throw new Exception('the radix $radix is not from 2 to 36');
}

package std.text.unicode;

import std.text.Storage;
import std.text.StringBuilder;
import std.text.unicode.Unicode;

/**
	Unicode's default case conversion (the Unicode Standard, 3.13): each code point's full mapping where SpecialCasing has
	an unconditional one (`ß` uppercases to `SS`, `İ` lowercases to `i̇`), else its simple one, and Final_Sigma: a capital
	sigma lowercases to `ς` at the end of a word, else to `σ`. No language's own rules (Turkish, Lithuanian) apply.
**/
internal class CaseMapping {
	static inline final CAPITAL_SIGMA = 0x3A3;
	static inline final SMALL_SIGMA = 0x3C3;
	static inline final FINAL_SIGMA = 0x3C2;

	/** `text` lowercased. */
	public static function lower(text:String):String
		return map(text, true);

	/** `text` uppercased. */
	public static function upper(text:String):String
		return map(text, false);

	static function map(text:String, lowercase:Bool):String {
		var out = new StringBuilder(), offset = 0, end = Storage.end(text);
		while (offset < end) {
			var code = Storage.codePointAt(text, offset), next = Storage.next(text, offset);
			if (code < 0x80) {
				if (lowercase)
					out.appendChar(code >= 65 && code <= 90 ? code + 32 : code);
				else
					out.appendChar(code >= 97 && code <= 122 ? code - 32 : code);
			} else if (lowercase && code == CAPITAL_SIGMA)
				out.appendChar(finalSigma(text, offset, next) ? FINAL_SIGMA : SMALL_SIGMA);
			else {
				var full = Unicode.special(code, lowercase);
				if (full != null) {
					for (each in full)
						out.appendChar(each);
				} else
					out.appendChar(lowercase ? Unicode.lower(code) : Unicode.upper(code));
			}
			offset = next;
		}
		return out.toString();
	}

	/**
		Whether the sigma from `start` to `after` ends a word, as Final_Sigma says: a cased letter comes before it and none
		after it, case-ignorable code points between them skipped.
	**/
	static function finalSigma(text:String, start:Int, after:Int):Bool {
		var before = false, at = start;
		while (at > 0) {
			at = Storage.previous(text, at);
			var code = Storage.codePointAt(text, at);
			if (!Unicode.isCaseIgnorable(code)) {
				before = Unicode.isCased(code);
				break;
			}
		}
		if (!before)
			return false;
		at = after;
		var end = Storage.end(text);
		while (at < end) {
			var code = Storage.codePointAt(text, at);
			if (!Unicode.isCaseIgnorable(code))
				return !Unicode.isCased(code);
			at = Storage.next(text, at);
		}
		return true;
	}
}

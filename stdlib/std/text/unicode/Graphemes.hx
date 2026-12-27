package std.text.unicode;

import std.text.Storage;
import std.text.unicode.Unicode;

/**
	Extended grapheme clusters, the user-perceived characters of UAX #29, by its rules GB3 to GB999 (with GB9c, the Indic
	conjuncts, and GB11, the emoji ZWJ sequences), read from `Unicode.graphemeBreak`. ASCII text other than a CR before a
	LF breaks after every code point and never reads the table.
 **/
internal class Graphemes {
	static inline final CR = 1;
	static inline final LF = 2;
	static inline final CONTROL = 3;
	static inline final EXTEND = 4;
	static inline final ZWJ = 5;
	static inline final REGIONAL_INDICATOR = 6;
	static inline final PREPEND = 7;
	static inline final SPACING_MARK = 8;
	static inline final L = 9;
	static inline final V = 10;
	static inline final T = 11;
	static inline final LV = 12;
	static inline final LVT = 13;

	static inline final PICTOGRAPHIC = 16;
	static inline final CONJUNCT_LINKER = 1;
	static inline final CONJUNCT_CONSONANT = 2;
	static inline final CONJUNCT_EXTEND = 3;

	/** The storage offset where the grapheme cluster that starts at `offset`, before the end of `text`, ends. */
	public static function clusterEnd(text:String, offset:Int):Int {
		var end = Storage.end(text), code = Storage.codePointAt(text, offset), at = Storage.next(text, offset);
		if (at >= end)
			return at;
		var next = Storage.codePointAt(text, at);
		if (code < 0x80 && next < 0x80)
			return code == "\r".code && next == "\n".code ? at + 1 : at;
		var value = Unicode.graphemeBreak(code), previous = value & 15;
		// What the cluster so far has read: a run of regional indicators, an emoji and its extenders (2 once a ZWJ follows
		// them), and an Indic consonant and its extenders and linkers (2 once a linker is among them).
		var indicators = previous == REGIONAL_INDICATOR ? 1 : 0,
			emoji = (value & PICTOGRAPHIC) != 0 ? 1 : 0,
			conjunct = (value >> 5) == CONJUNCT_CONSONANT ? 1 : 0;
		while (at < end) {
			var nextValue = Unicode.graphemeBreak(next), property = nextValue & 15, incb = nextValue >> 5;
			if (breaksBetween(previous, property, nextValue, indicators, emoji, conjunct))
				return at;
			emoji = (nextValue & PICTOGRAPHIC) != 0 ? 1 : emoji == 1 && property == EXTEND ? 1 : emoji == 1
				&& property == ZWJ ? 2 : 0;
			conjunct = incb == CONJUNCT_CONSONANT ? 1 : conjunct > 0
				&& incb == CONJUNCT_EXTEND ? conjunct : conjunct > 0
				&& incb == CONJUNCT_LINKER ? 2 : 0;
			indicators = property == REGIONAL_INDICATOR ? indicators + 1 : 0;
			previous = property;
			at = Storage.next(text, at);
			if (at < end)
				next = Storage.codePointAt(text, at);
		}
		return at;
	}

	static function breaksBetween(previous:Int, property:Int, nextValue:Int, indicators:Int, emoji:Int,
			conjunct:Int):Bool {
		if (previous == CR && property == LF) // GB3
			return false;
		if (previous == CONTROL || previous == CR || previous == LF) // GB4
			return true;
		if (property == CONTROL || property == CR || property == LF) // GB5
			return true;
		if (previous == L && (property == L || property == V || property == LV || property == LVT)) // GB6
			return false;
		if ((previous == LV || previous == V) && (property == V || property == T)) // GB7
			return false;
		if ((previous == LVT || previous == T) && property == T) // GB8
			return false;
		if (property == EXTEND || property == ZWJ || property == SPACING_MARK || previous == PREPEND) // GB9, GB9a, GB9b
			return false;
		if (conjunct == 2 && (nextValue >> 5) == CONJUNCT_CONSONANT) // GB9c
			return false;
		if (emoji == 2 && (nextValue & PICTOGRAPHIC) != 0) // GB11
			return false;
		if (previous == REGIONAL_INDICATOR && property == REGIONAL_INDICATOR && indicators % 2 == 1) // GB12, GB13
			return false;
		return true; // GB999
	}
}

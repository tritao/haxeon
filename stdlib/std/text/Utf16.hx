package std.text;

import std.text.Storage;

// UTF-16 code units, for the protocol boundaries that count in them (ADR 0012): LSP positions, the columns the formatter and
// diagnostics lay out, Win32 and JavaScript interop, and `--compat=haxe`. A code point above 0xFFFF takes two units, any
// other one. Text itself is read through `TextIndex` and `Utf8Bytes`, not through these.
//
// A caller that converts many positions of one text passes the last pair it converted, `fromUnits` units at `fromIndex`, to
// count on from there, which keeps a scan forward linear. The two are given together, come from the same text, and are not
// after what is asked for.

/** How many UTF-16 code units `text` takes. */
function unitCount(text:String):Int
	return Storage.unitsOfOffset(text, Storage.end(text), 0, 0);

/**
	The index `units` UTF-16 code units into `text`. A count past the text's answers its end, and one between the two
	surrogates of a code point the index after that code point. A negative count throws, as does a bad hint.
 **/
function indexAtUnit(text:String, units:Int, ?fromUnits:Int, ?fromIndex:TextIndex):TextIndex {
	if (units < 0)
		throw Exception('the UTF-16 unit count $units is negative');
	var from = hint(text, fromUnits, fromIndex);
	if (from.units > units)
		throw Exception('the hint, ${from.units} units, is after the $units asked for');
	return TextIndex(Storage.offsetOfUnits(text, units, from.units, from.offset));
}

/**
	How many UTF-16 code units come before `index` in `text`. Throws for an index outside the text or inside a code point, and
	for a bad hint.
 **/
function unitsAt(text:String, index:TextIndex, ?fromUnits:Int, ?fromIndex:TextIndex):Int {
	var offset = checkedOffset(text, index), from = hint(text, fromUnits, fromIndex);
	if (from.offset > offset)
		throw Exception("the hint is after the index asked for");
	return Storage.unitsOfOffset(text, offset, from.units, from.offset);
}

internal function checkedOffset(text:String, index:TextIndex):Int {
	var offset = index.offset();
	if (!Storage.isBoundary(text, offset))
		throw Exception("the index is outside the text or inside a code point");
	return offset;
}

/** The pair to count on from: the start of the text when none is given. */
internal function hint(text:String, units:Null<Int>, index:Null<TextIndex>):{units:Int, offset:Int} {
	if (units == null && index == null)
		return {units: 0, offset: 0};
	if (units == null || index == null || units < 0)
		throw Exception("a hint is a count of units, not negative, and its index, given together");
	return {units: units, offset: checkedOffset(text, index)};
}

// The Unicode tables std.text and std.regex read (std.text.unicode), spot-checked on every target; scripts/generators/unicode-tables.py
// generates them, and they were checked against the Unicode data for every code point when generated.
import std.text.unicode.Tables;
import std.text.unicode.Unicode;

function categoryOf(code:Int):String
	return Tables.categoryNames()[Unicode.category(code)];

function main():Int {
	if (categoryOf("A".code) != "Lu" || categoryOf("é".code) != "Ll" || categoryOf(0x663) != "Nd"
		|| categoryOf(0x10FFFF) != "Cn"
		|| categoryOf(" ".code) != "Zs" || categoryOf(0x1F600) != "So")
		return 1;
	var greek = Unicode.scriptIndex("greek");
	if (greek < 0 || Unicode.scriptIndex("Grek") != greek || Unicode.scriptIndex("no such script") != -1)
		return 2;
	var ranges = Unicode.scriptRanges(greek), alpha = false;
	for (index in 0...(ranges.length >> 1))
		if (ranges[index * 2] <= 0x3B1 && 0x3B1 <= ranges[index * 2 + 1])
			alpha = true;
	if (!alpha)
		return 3;
	// Kelvin sign folds to k; ß has a full uppercase of two letters; Σ lowercases simply to σ.
	if (Unicode.fold(0x212A) != "k".code || Unicode.lower("Ä".code) != "ä".code || Unicode.upper("ÿ".code) != 0x178
		|| Unicode.lower(0x3A3) != 0x3C3)
		return 4;
	var sharp = Unicode.special("ß".code, false);
	if (sharp == null || sharp.join(",") != "83,83" || Unicode.special("a".code, false) != null)
		return 5;
	var orbit = Unicode.caseOrbit("k".code);
	orbit.sort((left, right) -> left - right);
	if (orbit.join(",") != "75,107,8490")
		return 6;
	// Grapheme breaks: CR is 1, a regional indicator 6, and an emoji is Extended_Pictographic (+16).
	if (Unicode.graphemeBreak(13) != 1 || Unicode.graphemeBreak(0x1F1E6) != 6
		|| (Unicode.graphemeBreak(0x1F600) & 16) == 0)
		return 7;
	if (!Unicode.isCased("a".code) || Unicode.isCased("1".code) || !Unicode.isCaseIgnorable("'".code))
		return 8;
	return 42;
}

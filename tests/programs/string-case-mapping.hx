// toLowerCase and toUpperCase map by Unicode's default case conversion, the same on every target: full mappings where
// SpecialCasing has unconditional ones, the final sigma by its context, and ASCII text through the runtime.
function main():Int {
	if ("Hello World".toLowerCase() != "hello world" || "Hello World".toUpperCase() != "HELLO WORLD")
		return 1;
	if ("ÀÉÎÕÜ".toLowerCase() != "àéîõü" || "àéîõü".toUpperCase() != "ÀÉÎÕÜ" || "Ab-ç".toUpperCase() != "AB-Ç")
		return 2;
	// Full mappings: one code point to several.
	if ("straße".toUpperCase() != "STRASSE" || "İ".toLowerCase() != "i\u{307}" || "ﬁ".toUpperCase() != "FI")
		return 3;
	// A capital sigma lowercases to ς only where it ends a word.
	if ("ΟΔΟΣ".toLowerCase() != "οδος" || "ΣΑ".toLowerCase() != "σα" || "Σ".toLowerCase() != "σ"
		|| "ΟΔΟΣ ΚΑΙ".toLowerCase() != "οδος και")
		return 4;
	if ("ı".toUpperCase() != "I" || "ǅ".toLowerCase() != "ǆ" || "ǅ".toUpperCase() != "Ǆ"
		|| "😀a".toUpperCase() != "😀A")
		return 5;
	// The ASCII test reads eight bytes at a time: every length across several words, with the one code point that is not
	// ASCII at each position, which the ASCII mapping would leave as it is.
	var lowers = [""], uppers = [""];
	if ("".toUpperCase() != "" || "".toLowerCase() != "")
		return 6;
	for (length in 0...81) {
		var lower = lowers[length], upper = uppers[length];
		if (lower.toUpperCase() != upper || upper.toLowerCase() != lower)
			return 7;
		for (at in 0...length + 1) {
			var mixed = lowers[at] + "é" + lowers[length - at], mapped = uppers[at] + "É" + uppers[length - at];
			if (mixed.toUpperCase() != mapped || mapped.toLowerCase() != mixed)
				return 8;
		}
		lowers.push(lower + "a");
		uppers.push(upper + "A");
	}
	return 42;
}

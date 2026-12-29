package compiler;

/**
 * Sizes in UTF-16 code units, for the edges that count in them: the columns the formatter and the diagnostics printer lay out,
 * and the range offsets an editor gives (ADR 0012).
 */
class Utf16Text {
	/** How many UTF-16 code units `text` takes: two for a code point above 0xFFFF, one for any other. */
	public static function length(text:String):Int {
		var units = 0;
		for (code in text.codePoints())
			units += code >= 0x10000 ? 2 : 1;
		return units;
	}
}

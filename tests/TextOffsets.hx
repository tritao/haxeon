/**
 * Where a needle stands in a test's source text, as the compiler counts it: in UTF-8 bytes, the unit of `SourceSpan` and of
 * the offsets the language service takes. -1 when the text does not hold the needle.
 */
class TextOffsets {
	public static function first(text:String, needle:String):Int {
		final found = text.find(needle);
		return found == null ? -1 : text.slice(text.startIndex(), found).byteLength();
	}

	/** The text between the byte offsets `start` and `end` (the end by default), each on a code point boundary. */
	public static function slice(text:String, start:Int, ?end:Int):String
		return haxe.io.Bytes.ofString(text).getString(start, (end ?? text.byteLength()) - start);

	public static function last(text:String, needle:String):Int {
		final found = text.findLast(needle);
		return found == null ? -1 : text.slice(text.startIndex(), found).byteLength();
	}
}

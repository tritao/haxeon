package std.text;

/**
 * A position in a text, between two of its code points or at either end: what a search answers and a slice takes (ADR 0012).
 * Its number is the text's storage offset, which differs by target and will change, so it is not offered. An index means
 * something only in the text it came from: `text.startIndex()`, `text.endIndex()`, a search, or a step with
 * `text.indexAfter(index)` and `text.indexBefore(index)`.
 */
abstract TextIndex(Int) {
	@:noGc internal inline function new(offset:Int)
		this = offset;

	/** Whether this index comes before `other`, in the same text. */
	@:noGc public inline function isBefore(other:TextIndex):Bool
		return this < other.offset();

	/** Whether this index is the same position as `other`, in the same text. */
	@:noGc public inline function equals(other:TextIndex):Bool
		return this == other.offset();

	/** The storage offset, for the methods that read the text at this index. */
	@:noGc internal inline function offset():Int
		return this;
}

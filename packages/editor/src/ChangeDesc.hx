package haxeon.editor;

/** How position mapping treats a position beside deleted or replaced content. */
enum MapMode {
	/** Always maps to a position in the resulting document. */
	Simple;

	/** Returns null when the position lies strictly inside deleted content. */
	TrackDel;

	/** Returns null when the content immediately before the position was deleted. */
	TrackBefore;

	/** Returns null when the content immediately after the position was deleted. */
	TrackAfter;
}

/** Whether a changed section overlaps a range. */
enum RangeTouch {
	/** No changed section touches the range. */
	None;

	/** At least one changed section touches or overlaps the range. */
	Touches;

	/** A single changed section lies strictly around the entire range. */
	Covers;
}

/** One replacement of old document positions `start...end` by `insertedLength` code points. */
struct ChangeSpan implements Equatable {
	/** Start offset of the replaced range in the old document. */
	public final start:Int;

	/** End offset of the replaced range in the old document. */
	public final end:Int;

	/** Length of the replacement text inserted in its place. */
	public final insertedLength:Int;

	/** Creates a replacement span `start...end` -> `insertedLength`. */
	public function new(start:Int, end:Int, insertedLength:Int) {
		this.start = start;
		this.end = end;
		this.insertedLength = insertedLength;
	}
}

/**
 * Length-only description of document changes (CodeMirror-style `ChangeDesc`).
 *
 * Sections are `[oldLength, insertedLength]` pairs; an inserted length of -1
 * marks content kept unchanged. Derived positions, anchors, and ranges move
 * through edits with `mapPosition` / `mapPos`, never by diffing text.
 */
class ChangeDesc {
	/** Document length before the change, in code points. */
	public final length:Int;

	/** Document length after the change, in code points. */
	public final newLength:Int;

	/** True when this change modifies no ranges. */
	public var empty:Bool {
		get return sections.length == 0 || (sections.length == 2 && sections[1] < 0);
	}

	function new(final sections:Array<Int>) {
		var before = 0;
		var after = 0;
		var index = 0;
		while (index < sections.length) {
			var oldLength = sections[index++];
			var inserted = sections[index++];
			before += oldLength;
			after += inserted < 0 ? oldLength : inserted;
		}
		length = before;
		newLength = after;
	}

	/** A no-op change that leaves a document of `documentLength` untouched. */
	public static function none(documentLength:Int):ChangeDesc {
		if (documentLength < 0)
			throw Exception("Document length cannot be negative");
		var builder:Array<Int> = [];
		appendKeep(builder, documentLength);
		return ChangeDesc(builder);
	}

	/** One replacement of `start...end` by `insertedLength` code points. */
	public static function replacement(documentLength:Int, start:Int, end:Int,
			insertedLength:Int):ChangeDesc
		return fromSpans(documentLength, [ChangeSpan(start, end, insertedLength)]);

	/** Builds a change description from ascending, non-overlapping replacements in old document coordinates. */
	public static function fromSpans(documentLength:Int, spans:Array<ChangeSpan>):ChangeDesc {
		if (documentLength < 0)
			throw Exception("Document length cannot be negative");
		var builder:Array<Int> = [];
		var position = 0;
		for (span in spans) {
			if (span.start < position || span.end < span.start || span.end > documentLength
				|| span.insertedLength < 0) {
				throw Exception("Change replacements must be ascending, non-overlapping and inside the document");
			}
			appendKeep(builder, span.start - position);
			appendReplace(builder, span.end - span.start, span.insertedLength);
			position = span.end;
		}
		appendKeep(builder, documentLength - position);
		return ChangeDesc(builder);
	}

	/**
	 * Maps an old document position into the new document.
	 *
	 * `assoc < 0` stays before an insertion at `position`; `assoc >= 0` moves after it.
	 * Returns null when the content tracked by `mode` was deleted.
	 */
	public function mapPosition(position:Int, assoc:Int = -1, mode:MapMode = MapMode.Simple):Null<Int> {
		if (position < 0)
			throw Exception("Position is outside the changed document");
		var posA = 0;
		var posB = 0;
		var index = 0;
		while (index < sections.length) {
			var oldLength = sections[index++];
			var inserted = sections[index++];
			var endA = posA + oldLength;
			if (inserted < 0) {
				if (endA > position)
					return posB + (position - posA);
				posB += oldLength;
			} else {
				if (mode != MapMode.Simple && endA >= position
					&& ((mode == MapMode.TrackDel && posA < position && endA > position)
					|| (mode == MapMode.TrackBefore && posA < position)
					|| (mode == MapMode.TrackAfter && endA > position))) {
					return null;
				}
				if (endA > position || (endA == position && assoc < 0 && oldLength == 0))
					return position == posA || assoc < 0 ? posB : posB + inserted;
				posB += inserted;
			}
			posA = endA;
		}
		if (position > posA)
			throw Exception("Position is outside the changed document");
		return posB;
	}

	/** Alias for `mapPosition`. */
	public function mapPos(position:Int, assoc:Int = -1, mode:MapMode = MapMode.Simple):Null<Int>
		return mapPosition(position, assoc, mode);

	/** Returns the inverse length-only description mapping `newLength` back to `length`. */
	public function invert():ChangeDesc {
		var inverted:Array<Int> = [];
		var index = 0;
		while (index < sections.length) {
			var oldLength = sections[index++];
			var inserted = sections[index++];
			if (inserted < 0)
				appendKeep(inverted, oldLength);
			else
				appendReplace(inverted, inserted, oldLength);
		}
		return ChangeDesc(inverted);
	}

	/** Reports whether any changed section touches `from...to` or strictly covers it. */
	public function touchesRange(from:Int, ?to:Int):RangeTouch {
		var last = to ?? from;
		var position = 0;
		var index = 0;
		while (index < sections.length && position <= last) {
			var oldLength = sections[index++];
			var inserted = sections[index++];
			var end = position + oldLength;
			if (inserted >= 0 && position <= last && end >= from)
				return position < from && end > last ? RangeTouch.Covers : RangeTouch.Touches;
			position = end;
		}
		return RangeTouch.None;
	}

	/** Calls `visit(fromA, toA, fromB, toB)` for each changed section in document order. */
	public function forEachChange(visit:(Int, Int, Int, Int) -> Void):Void {
		var posA = 0;
		var posB = 0;
		var index = 0;
		while (index < sections.length) {
			var oldLength = sections[index++];
			var inserted = sections[index++];
			if (inserted < 0) {
				posA += oldLength;
				posB += oldLength;
			} else {
				visit(posA, posA + oldLength, posB, posB + inserted);
				posA += oldLength;
				posB += inserted;
			}
		}
	}

	/** Returns the composed change that applies `this` and then `next` (which must start from `newLength`). */
	public function compose(next:ChangeDesc):ChangeDesc {
		if (next.length != newLength)
			throw Exception("Composed changes must continue from the same document length");
		var builder:Array<Int> = [];
		var first = sections;
		var second = next.sections;
		var firstIndex = 0;
		var secondIndex = 0;
		var firstUsed = 0;
		var secondUsed = 0;
		var firstReplacedTaken = false;
		var secondInsertedTaken = false;
		while (true) {
			var firstHas = firstIndex < first.length;
			var secondHas = secondIndex < second.length;
			if (firstHas && first[firstIndex + 1] == 0) {
				appendReplace(builder, first[firstIndex], 0);
				firstIndex += 2;
				firstUsed = 0;
				firstReplacedTaken = false;
				continue;
			}
			if (secondHas && second[secondIndex] == 0) {
				appendReplace(builder, 0, second[secondIndex + 1]);
				secondIndex += 2;
				secondUsed = 0;
				secondInsertedTaken = false;
				continue;
			}
			if (!firstHas && !secondHas)
				break;
			if (!firstHas || !secondHas)
				throw Exception("Composed changes do not describe the same intermediate document");
			var firstChanged = first[firstIndex + 1] >= 0;
			var secondChanged = second[secondIndex + 1] >= 0;
			var firstMiddle = firstChanged ? first[firstIndex + 1] : first[firstIndex];
			var secondMiddle = second[secondIndex];
			var span = (firstMiddle - firstUsed).min(secondMiddle - secondUsed);
			var oldPart = span;
			if (firstChanged) {
				oldPart = firstReplacedTaken ? 0 : first[firstIndex];
				firstReplacedTaken = true;
			}
			var newPart = span;
			if (secondChanged) {
				newPart = secondInsertedTaken ? 0 : second[secondIndex + 1];
				secondInsertedTaken = true;
			}
			if (firstChanged || secondChanged)
				appendReplace(builder, oldPart, newPart);
			else
				appendKeep(builder, span);
			firstUsed += span;
			secondUsed += span;
			if (firstUsed == firstMiddle) {
				firstIndex += 2;
				firstUsed = 0;
				firstReplacedTaken = false;
			}
			if (secondUsed == secondMiddle) {
				secondIndex += 2;
				secondUsed = 0;
				secondInsertedTaken = false;
			}
		}
		return ChangeDesc(builder);
	}

	/** Compact human-readable section listing (e.g. `"2 3:4 5"`). */
	public function toString():String {
		var parts:Array<String> = [];
		var index = 0;
		while (index < sections.length) {
			var oldLength = sections[index++];
			var inserted = sections[index++];
			parts.push(inserted < 0 ? '$oldLength' : '$oldLength:$inserted');
		}
		return parts.join(" ");
	}

	static function appendKeep(sections:Array<Int>, length:Int):Void {
		if (length <= 0)
			return;
		var last = sections.length - 2;
		if (last >= 0 && sections[last + 1] < 0) {
			sections[last] += length;
		}
		else {
			sections.push(length);
			sections.push(-1);
		}
	}

	static function appendReplace(sections:Array<Int>, oldLength:Int, inserted:Int):Void {
		if (oldLength <= 0 && inserted <= 0)
			return;
		var last = sections.length - 2;
		if (last >= 0 && sections[last + 1] >= 0) {
			sections[last] += oldLength;
			sections[last + 1] += inserted;
		} else {
			sections.push(oldLength);
			sections.push(inserted);
		}
	}
}

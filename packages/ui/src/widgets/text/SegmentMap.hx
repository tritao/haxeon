package haxeon.ui.widgets.text;

import haxeon.editor.SumTree;
import haxeon.editor.SumTree.SeekBias;
import haxeon.editor.SumTree.SumTreeCursor;
import haxeon.ui.Color;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.TextDirection;
import haxeon.ui.TextStyle.TextPaintRun;
import haxeon.ui.widgets.text.TextDecoration.TextInlineHint;

/**
 * Flat value-type display summary summed over a run of lines in a `SegmentMap`.
 *
 * Stored by value inside `SumTree` nodes (zero heap allocations per summary) so
 * seeks by line, document offset, vertical height, or realized layout count run
 * in O(log n).
 */
struct SegmentSummary implements Equatable {
	/** Identity summary for an empty range. */
	public static final zero:SegmentSummary = SegmentSummary(0, 0, 0, 0.0, 0.0, 0, 0);

	/** Logical lines starting in this subtree. */
	public final lines:Int;

	/** Document code points covered, counting one line break per logical line. */
	public final span:Int;

	/** Visual rows covered (measured or estimated). */
	public final rows:Int;

	/** Total vertical height in logical pixels (measured or estimated). */
	public final height:Float;

	/** Widest line measured so far in logical pixels. */
	public final width:Float;

	/** Number of segments currently holding a live native `TextLayout`. */
	public final realized:Int;

	/** Number of segments whose `(rows, height, width)` have been measured at least once. */
	public final measured:Int;

	/** Creates a segment summary. */
	public function new(lines:Int, span:Int, rows:Int, height:Float, width:Float, realized:Int,
			measured:Int) {
		this.lines = lines;
		this.span = span;
		this.rows = rows;
		this.height = height;
		this.width = width;
		this.realized = realized;
		this.measured = measured;
	}

	/** Associative binary combiner for `SumTree`. */
	public static function combine(left:SegmentSummary, right:SegmentSummary):SegmentSummary
		return SegmentSummary(left.lines + right.lines, left.span + right.span,
			left.rows + right.rows, left.height + right.height,
			left.width > right.width ? left.width : right.width,
			left.realized + right.realized, left.measured + right.measured);
}

/** One visual row inside a single segment, relative to the segment's start offset and top y. */
struct SegmentVisualRow implements Equatable {
	/** Local start code-point offset. */
	public final start:Int;

	/** Local end code-point offset. */
	public final end:Int;

	/** Local top offset in logical pixels. */
	public final top:Float;

	/** Local bottom offset in logical pixels. */
	public final bottom:Float;

	/** Creates a segment-local visual row record. */
	public function new(start:Int, end:Int, top:Float, bottom:Float) {
		this.start = start;
		this.end = end;
		this.top = top;
		this.bottom = bottom;
	}
}

/**
 * One logical line, one piece of a cut long line (a segment), or a collapsed run
 * of unshaped lines (a gap).
 *
 * A segment retains its measured `(rows, height, width)` and cached local rows
 * even after its native `TextLayout` is evicted and disposed, so scrollbar height
 * and visual geometry remain stable without jumps.
 *
 * A line exceeding `LineCutter.threshold` is stored as a chain of pieces:
 * the first has `lines == 1`, the last has `breaks == 1`, and interior pieces
 * have `lines == 0 && breaks == 0`.
 */
class LayoutSegment {
	/** True when this entry represents a collapsed run of one or more unshaped logical lines. */
	public final gap:Bool;

	/** Logical lines that begin in this item (`>= 1` for a gap, `1` for a line start, `0` for a continuation piece). */
	public var lines:Int;

	/** Trailing line breaks owned by this item (`lines` for a gap, `1` for a line end, `0` for a non-final piece). */
	public var breaks:Int;

	/** Document code points in this item, excluding trailing line breaks. */
	public var characters:Int;

	/** Visual row count (measured once shaped, otherwise estimated). */
	public var rows:Int;

	/** Vertical height in logical pixels (measured once shaped, otherwise estimated). */
	public var height:Float;

	/** Measured horizontal width in logical pixels (`0.0` while unmeasured). */
	public var width:Float;

	/** True once this segment has been shaped at least once for the current width/style (retained across eviction). */
	public var measured:Bool;

	/** True when this segment is visually hidden inside a collapsed code-folding range. */
	public var hidden:Bool;

	/** Live native shaped layout, or null while unrealized or evicted. */
	public var layout:Null<TextLayout>;

	/** Optional mid-line inlay projection when inline hints are shaped into `layout` as inline objects. */
	public var inlayProjection:Null<SegmentInlayProjection>;

	/** Shared base direction for pieces of a cut line; `Auto` for ordinary lines. */
	public var direction:TextDirection;

	/** Monotonic frame stamp of the most recent access or paint, used for LRU eviction. */
	public var usedFrame:Int;

	/** Last foreground color uploaded to `layout`. */
	public var renderColor:Null<Color>;

	/** Last paint runs uploaded to `layout`. */
	public var renderRanges:Null<Array<TextPaintRun>>;

	/** Reusable buffer of last packed `(start, end, rgba32)` triplets uploaded to `layout`. */
	public var renderPackedRanges:Null<Array<Int>>;

	/** Whether `renderPackedRanges` reflects the current native layout state. */
	public var hasRenderPackedRanges:Bool;

	/** Cached local visual rows for this segment, preserved across eviction until invalidated. */
	public var rowsCache:Null<Array<SegmentVisualRow>>;

	/** Whether this segment's text ends with `\r` (part of a CRLF pair before the segment's `\n`). */
	public var endsWithCr:Bool;

	/** Cached baseline y of caret 0 on this segment. */
	public var firstCaretY:Float;

	/** Whether `firstCaretY` is valid. */
	public var hasFirstCaretY:Bool;

	var whitespaceText:Null<String>;
	var whitespace:Array<{start:Int, end:Int, kind:Int}>;
	var directionText:Null<String>;
	var rightToLeft:Bool;

	/** Creates a gap or segment entry. */
	public function new(gap:Bool, lines:Int, breaks:Int, characters:Int, rows:Int, height:Float) {
		this.gap = gap;
		this.lines = lines;
		this.breaks = breaks;
		this.characters = characters;
		this.rows = rows;
		this.height = height;
		width = 0.0;
		measured = false;
		hidden = false;
		layout = null;
		inlayProjection = null;
		direction = TextDirection.Auto;
		usedFrame = 0;
		renderColor = null;
		renderRanges = null;
		renderPackedRanges = null;
		hasRenderPackedRanges = false;
		rowsCache = null;
		endsWithCr = false;
		firstCaretY = 0.0;
		hasFirstCaretY = false;
		whitespaceText = null;
		whitespace = [];
		directionText = null;
		rightToLeft = false;
	}

	/** Returns the effective vertical height contributed to layout (`0.0` while hidden). */
	public inline function effectiveHeight():Float
		return hidden ? 0.0 : height;

	/** Returns the flat value `SegmentSummary` for this item. */
	public function summary():SegmentSummary
		return SegmentSummary(lines, characters + breaks, hidden ? 0 : rows,
			hidden ? 0.0 : height, hidden ? 0.0 : width, layout == null ? 0 : 1,
			measured ? 1 : 0);

	/**
	 * Whether `value` contains any strong right-to-left character or bidi override mark.
	 * Cached against `value` so repeated width or underline checks avoid rescanning.
	 */
	public function hasRightToLeftText(value:String):Bool {
		if (directionText == value)
			return rightToLeft;
		directionText = value;
		rightToLeft = false;
		for (code in value.codePoints()) {
			if ((code >= 0x0590 && code <= 0x08ff) || (code >= 0xfb1d && code <= 0xfdff)
				|| (code >= 0xfe70 && code <= 0xfeff) || code == 0x200f || code == 0x202b || code == 0x202e
				|| code == 0x2067 || (code >= 0x10800 && code <= 0x10fff) || (code >= 0x1e800 && code <= 0x1efff)) {
				rightToLeft = true;
				break;
			}
		}
		return rightToLeft;
	}

	/** Returns cached local whitespace token spans (0 = space, 1 = tab, 2 = line break) for `value`. */
	public function whitespaceTokens(value:String):Array<{start:Int, end:Int, kind:Int}> {
		if (whitespaceText == value)
			return whitespace;
		whitespaceText = value;
		whitespace = [];
		var point = 0;
		var afterReturn = false;
		for (code in value.codePoints()) {
			if (code == 10 && afterReturn) {
				whitespace[whitespace.length - 1].end = point + 1;
				afterReturn = false;
				point++;
				continue;
			}
			var kind = code == 32 ? 0 : code == 9
				? 1 : (code == 10 || code == 13 || code == 0x85 || code == 0x2028 || code == 0x2029) ? 2 : -1;
			if (kind >= 0)
				whitespace.push({start: point, end: point + 1, kind: kind});
			afterReturn = code == 13;
			point++;
		}
		return whitespace;
	}
}

/** Estimates visual rows and heights for unshaped lines and gaps in both unwrapped and wrapped modes. */
class HeightOracle {
	/** Height of one visual row in logical pixels. */
	public var rowHeight:Float = 20.0;

	/** Active wrap width in logical pixels. */
	public var wrapWidth:Float = 1.0e30;

	/** True when wrapping is active at a finite width. */
	public var wraps:Bool = false;

	/** Average horizontal advance per code point, refined from single-row shaped segments. */
	public var advance:Float = 8.0;

	var sampledWidth:Float = 0.0;
	var sampledCharacters:Float = 0.0;

	/** Creates an oracle with default font metrics until probed. */
	public function new() {}

	/** Resets the running average advance from a probe measurement. */
	public function seed(nextAdvance:Float):Void {
		advance = nextAdvance > 0.1 ? nextAdvance : 8.0;
		sampledWidth = 0.0;
		sampledCharacters = 0.0;
	}

	/** Returns true while additional single-row samples should refine `advance`. */
	public function wantsSamples():Bool
		return sampledCharacters < 20000.0;

	/** Incorporates one measured single-row segment into the average character advance. */
	public function learn(width:Float, characters:Int):Void {
		if (characters <= 0 || width <= 0.0)
			return;
		sampledWidth += width;
		sampledCharacters += characters;
		advance = sampledWidth / sampledCharacters;
	}

	/** Estimates total visual rows for `lines` logical lines containing `characters` total code points. */
	public function rows(lines:Int, characters:Int):Int {
		if (!wraps || lines <= 0)
			return lines.max(0);
		if (characters <= 0)
			return lines;
		var perLine = characters / lines;
		var perRow = (perLine * advance / wrapWidth).ceil().toInt();
		if (perRow <= 1)
			return lines;
		var total = lines * perRow;
		return total > 2000000000 ? 2000000000 : total;
	}

	/** Builds a collapsed gap covering `lines` logical lines and `characters` non-break code points. */
	public function gap(lines:Int, characters:Int):LayoutSegment {
		var safeChars = characters < 0 ? 0 : characters;
		var estimated = rows(lines, safeChars);
		return LayoutSegment(true, lines, lines, safeChars, estimated, (estimated * rowHeight).max(1.0));
	}

	/** Builds an unrealized single-line segment with `characters` code points. */
	public function line(characters:Int):LayoutSegment
		return piece(characters, 1, 1);

	/** Builds an unrealized segment or piece of a cut line. */
	public function piece(characters:Int, startsLine:Int, endsLine:Int):LayoutSegment {
		var safeChars = characters < 0 ? 0 : characters;
		var estimated = rows(1, safeChars);
		return LayoutSegment(false, startsLine, endsLine, safeChars, estimated, (estimated * rowHeight).max(1.0));
	}
}

/**
 * `SumTree`-backed map of line segments, cut-line pieces, and unshaped gaps.
 *
 * Seekable in O(log n) by logical line, document code-point offset, vertical height,
 * or realized-layout ordinal.
 */
class SegmentMap {
	var tree:SumTree<LayoutSegment, SegmentSummary>;

	/** Number of items (gaps + segments + pieces) currently stored. */
	public var length:Int {
		get return tree.length;
	}

	/** Creates an empty segment map. */
	public function new() {
		tree = newTree([]);
	}

	/** Replaces the entire map with `items` in O(items.length). */
	public function reset(items:Array<LayoutSegment>):Void
		tree = newTree(items);

	/** Total summary across all items in the map. */
	public function summary():SegmentSummary
		return tree.summary();

	/** Reports the first broken `SumTree` structural invariant, or null when valid. */
	public function validate():Null<String>
		return tree.validate();

	/** Replaces items `start...end` with `items` in O(log n + items.length). */
	public function replace(start:Int, end:Int, items:Array<LayoutSegment>):Void
		tree.replace(start, end, items);

	/** Recomputes cached summaries after the segment at `index` was updated. */
	public function refresh(index:Int):Void
		tree.refresh(index);

	/** Returns items `start...end` in document order. */
	public function slice(start:Int, end:Int):Array<LayoutSegment>
		return tree.slice(start, end);

	/** Returns the item at `index`. */
	public function get(index:Int):LayoutSegment
		return tree.get(index);

	/** Returns a cursor positioned at `index`. */
	public function at(index:Int):SumTreeCursor<LayoutSegment, SegmentSummary>
		return tree.cursorAt(index);

	/** Seeks the item whose logical lines include `line`. */
	public function seekLine(line:Int):SumTreeCursor<LayoutSegment, SegmentSummary>
		return tree.seek(lineDimension, line, SeekBias.Right);

	/** Seeks the item whose span includes document code-point `offset`. */
	public function seekOffset(offset:Int):SumTreeCursor<LayoutSegment, SegmentSummary>
		return tree.seek(spanDimension, offset, SeekBias.Right);

	/** Seeks the first item whose bottom edge lies strictly below `y`. */
	public function seekHeight(y:Float):SumTreeCursor<LayoutSegment, SegmentSummary>
		return tree.seek(heightDimension, y, SeekBias.Right);

	/** Seeks the `ordinal`th item currently holding a live `TextLayout`. */
	public function seekRealized(ordinal:Int):SumTreeCursor<LayoutSegment, SegmentSummary>
		return tree.seek(realizedDimension, ordinal, SeekBias.Right);

	static function summarize(item:LayoutSegment):SegmentSummary
		return item.summary();

	static function lineDimension(value:SegmentSummary):Float
		return value.lines;

	static function spanDimension(value:SegmentSummary):Float
		return value.span;

	static function heightDimension(value:SegmentSummary):Float
		return value.height;

	static function realizedDimension(value:SegmentSummary):Float
		return value.realized;

	static function newTree(items:Array<LayoutSegment>):SumTree<LayoutSegment, SegmentSummary>
		return SumTree.fromArray(items, summarize, SegmentSummary.combine, SegmentSummary.zero);
}

/** One mid-line inline hint injected as a 1-codepoint (`U+FFFC`) inline object into a segment's `TextLayout`. */
class SegmentInlayEntry {
	/** Document codepoint offset within the owning segment. */
	public final localDocOffset:Int;

	/** Visual codepoint offset of the `U+FFFC` placeholder inside `projectedText`. */
	public final visualIndex:Int;

	/** Original inline hint descriptor. */
	public final hint:TextInlineHint;

	/** Rendered pill width in logical pixels. */
	public final pillWidth:Float;

	/** Leading margin in logical pixels before the pill. */
	public final marginLeft:Float;

	/** Trailing margin in logical pixels after the pill. */
	public final marginRight:Float;

	/** Total reserved inline-object width in logical pixels. */
	public final objectWidth:Float;

	/** Reserved inline-object height in logical pixels. */
	public final objectHeight:Float;

	/** Creates an inlay entry mapping a segment-local offset to a shaped placeholder. */
	public function new(localDocOffset:Int, visualIndex:Int, hint:TextInlineHint,
			pillWidth:Float, marginLeft:Float, marginRight:Float,
			objectWidth:Float, objectHeight:Float) {
		this.localDocOffset = localDocOffset;
		this.visualIndex = visualIndex;
		this.hint = hint;
		this.pillWidth = pillWidth;
		this.marginLeft = marginLeft;
		this.marginRight = marginRight;
		this.objectWidth = objectWidth;
		this.objectHeight = objectHeight;
	}
}

/**
 * Bidirectional `localDocOffset <-> visualOffset` mapping for a single `LayoutSegment` that contains
 * mid-line inline hints shaped via NativeKit inline-object `TextShapingRun`s.
 *
 * Each hint inserts exactly one `U+FFFC` codepoint at `localDocOffset`. Plain segments keep
 * `inlayProjection == null` and pay zero mapping cost.
 */
class SegmentInlayProjection {
	/** Unprojected segment source text without `U+FFFC` placeholders. */
	public final rawText:String;

	/** Codepoint length of `rawText`. */
	public final rawLength:Int;

	/** Projected text containing one `U+FFFC` placeholder per inline hint. */
	public final projectedText:String;

	/** Codepoint length of `projectedText`. */
	public final projectedLength:Int;

	/** Sorted inlay entries embedded in this segment. */
	public final entries:Array<SegmentInlayEntry>;

	/** Resolved hint `TextStyle` used when measuring these entries. */
	public final style:TextStyle;

	/** Creates a bidirectional inlay projection for one segment. */
	public function new(rawText:String, rawLength:Int, projectedText:String,
			entries:Array<SegmentInlayEntry>, style:TextStyle) {
		this.rawText = rawText;
		this.rawLength = rawLength;
		this.projectedText = projectedText;
		this.projectedLength = rawLength + entries.length;
		this.entries = entries;
		this.style = style;
	}

	/**
	 * Maps a segment-local document codepoint offset to a visual codepoint offset inside `projectedText`.
	 * When `biasAfter` is false, offsets at an inlay land before it (caret / range end);
	 * when `biasAfter` is true, offsets at an inlay land after it (range start / forward step).
	 */
	public inline function docToVisual(localDoc:Int, biasAfter:Bool = false):Int {
		var shift = 0;
		for (entry in entries) {
			if (biasAfter ? entry.localDocOffset <= localDoc : entry.localDocOffset < localDoc)
				shift++;
			else
				break;
		}
		return localDoc + shift;
	}

	/** Maps a visual codepoint offset inside `projectedText` back to a segment-local document offset. */
	public inline function visualToDoc(visual:Int):Int {
		var before = 0;
		for (entry in entries) {
			if (entry.visualIndex < visual)
				before++;
			else
				break;
		}
		var doc = visual - before;
		return doc < 0 ? 0 : (doc > rawLength ? rawLength : doc);
	}

	/** Returns true when this projection already matches `hints[startIdx .. startIdx + count)` for `style`. */
	public function matches(hints:Array<TextInlineHint>, startIdx:Int, count:Int, segStart:Int,
			textEnd:Int, hintStyle:TextStyle):Bool {
		if (entries.length != count || style != hintStyle)
			return false;
		for (i in 0...count) {
			final hint = hints[startIdx + i];
			final entry = entries[i];
			final localDoc = (hint.offset - segStart).clamp(0, textEnd);
			if (entry.localDocOffset != localDoc || entry.hint != hint)
				return false;
		}
		return true;
	}
}

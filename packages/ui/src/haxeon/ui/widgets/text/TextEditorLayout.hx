package haxeon.ui.widgets.text;

import haxeon.ui.TextLayout.TextCaret;
import haxeon.ui.TextLayout.TextMetrics;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextLayout.TextRange;
import haxeon.ui.TextLayout.TextRangeRect;

import haxeon.editor.TextDocument.TextDocumentBuffer;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutContent;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.text.TextEditorState;

/**
	Retained layouts for bounded groups of paragraphs in one editor document.

	Unwrapped, a group is shaped the first time something needs its geometry (painting it, hit-testing or measuring
	it), not when the document is set, so opening a large document shapes only what is shown. Until then each of its
	paragraphs is one row of the first group's row height, which is exact for text of one line height. When a group
	is shaped and differs, the groups after it move, and a change above `scrollAnchorY` is reported through
	`takeScrollShift` so a view keeps its content in place. Wrapped text is shaped whole, since its rows depend on it.
**/
class TextEditorLayout implements Disposable {
	static inline var paragraphsPerLayout:Int = 64;
	static inline var maximumParagraphsPerLayout:Int = 128;
	/** Explicit code editing policy, independent of wrapping and syntax highlighting. */
	public var codeWordBoundaries:Bool = false;

	/** The whole text. */
	public var text(get, never):String;

	/** The width it wraps at, in logical pixels. */
	public var width(default, null):Float;
	/** Changes whenever edits or shaping constraints recompute paragraph geometry. */
	public var geometryRevision(default, null):Int = 0;
	/** Logical/visual row boundaries and vertical placement; unwrapped viewport widths do not change these. */
	public var visualRowsRevision(default, null):Int = 0;

	/** The font, size and spacing it is shaped with. */
	public var textStyle:TextStyle;

	/** The wrapping, alignment and line height it is laid out with. */
	public var paragraphStyle:ParagraphStyle;

	/** How many paragraphs the text has. */
	public var paragraphCount(get, never):Int;
	/** Supplies sorted, disjoint absolute codepoint ranges for one visible chunk.
	 * Ranges may extend beyond the requested chunk and are clipped to it.
	 * The provider is queried at paint time, so text edits can refresh styles.
	 */
	public var colorRangeProvider:Null<(Int, Int) -> Array<TextColorRange>>;

	/** Zero-allocation alternative to `colorRangeProvider`: writes sorted, disjoint `(start, end, rgba32)`
	 * triplets (absolute codepoint offsets and packed RGBA via `Color.toRgbaInt`) into the provided scratch
	 * buffer for one visible chunk. When set, takes precedence over `colorRangeProvider`.
	 */
	public var colorRangeBufferProvider:Null<(Int, Int, Array<Int>) -> Void>;

	/** Supplies the decorations of a range of the text, as `colorRangeProvider` its colors: queried at paint time. */
	public var decorationProvider:Null<(Int, Int) -> Array<TextDecoration>>;

	final fonts:FontCollection;
	final scratchColorBuffer:Array<Int> = [];
	var paragraphs:Array<TextEditorParagraphRecord>;
	var rangeGeometryCache:Array<TextEditorRangeGeometryCache>;
	var offsets:TextDocumentBuffer;
	var documentRevision:Int = -1;
	var paragraphLineCount:Int;
	var contentWidth:Float;
	var contentHeight:Float;
	/** The height of one row, estimated from the first group, for groups not yet shaped. */
	var estimatedRowHeight:Float = 0.0;
	/** True while recomputeMetrics places every group, so shaping one does not move the others meanwhile. */
	var placing:Bool = false;
	/** Where a view's content starts (its scroll offset); shaped groups above it move it by takeScrollShift. */
	public var scrollAnchorY:Float = 0.0;
	var scrollShift:Float = 0.0;
	var firstBaseline:Float;
	var hasBaseline:Bool;
	var disposed:Bool;

	/**
	 * A layout of `value` at `width`; `offsetMap` shares a document's buffer instead of a copy. Throws when the fonts
	 * are gone.
	 */
	public function new(fonts:FontCollection, value:String, width:Float, textStyle:TextStyle,
			paragraphStyle:ParagraphStyle, ?offsetMap:TextDocumentBuffer) {
		if (fonts == null || fonts.isDisposed())
			throw "Editor layout requires a live font collection";
		if (width <= 0.0 || textStyle == null || paragraphStyle == null)
			throw "Editor layout arguments are invalid";
		this.fonts = fonts;
		this.width = width;
		this.textStyle = textStyle;
		this.paragraphStyle = paragraphStyle;
		colorRangeProvider = null;
		colorRangeBufferProvider = null;
		decorationProvider = null;
		paragraphs = [];
		rangeGeometryCache = [];
		offsets = new TextDocumentBuffer("");
		paragraphLineCount = 0;
		contentWidth = 0.0;
		contentHeight = 0.0;
		firstBaseline = 0.0;
		hasBaseline = false;
		disposed = false;
		if (offsetMap == null)
			update(value, width, this.textStyle, this.paragraphStyle);
		else
			updateDocument(offsetMap, width, this.textStyle, this.paragraphStyle);
	}

	function get_paragraphCount():Int
		return paragraphLineCount;

	function get_text():String
		return offsets == null ? "" : offsets.text;

	static function chunkCount(offsetMap:TextDocumentBuffer):Int
		return ((offsetMap.paragraphCount() + paragraphsPerLayout - 1) / paragraphsPerLayout).toInt();

	static function chunkParagraphCount(offsetMap:TextDocumentBuffer, index:Int):Int
		return offsetMap.paragraphCount().min((index + 1) * paragraphsPerLayout) - index
			* paragraphsPerLayout;

	static function chunkRangeAt(offsetMap:TextDocumentBuffer, index:Int):TextRange {
		var firstParagraph = index * paragraphsPerLayout;
		var lastParagraph = (offsetMap.paragraphCount() - 1).min(firstParagraph + paragraphsPerLayout - 1);
		return new TextRange(offsetMap.paragraphRangeAtIndex(firstParagraph).start,
			offsetMap.paragraphRangeAtIndex(lastParagraph).end);
	}

	/** Updates only paragraph resources whose text or shaping inputs changed. */
	public function update(value:String, nextWidth:Float, nextTextStyle:TextStyle,
			nextParagraphStyle:ParagraphStyle, ?offsetMap:TextDocumentBuffer):Void {
		ensureLive();
		if (nextWidth <= 0.0 || nextTextStyle == null || nextParagraphStyle == null)
			throw "Editor layout update arguments are invalid";
		var actualText = value == null ? "" : value;
		var nextOffsets = offsetMap == null ? new TextDocumentBuffer(actualText) : offsetMap;
		if (nextOffsets.text != actualText)
			nextOffsets = new TextDocumentBuffer(actualText);
		updateDocument(nextOffsets, nextWidth, nextTextStyle, nextParagraphStyle);
	}

	/** Updates retained paragraph layouts directly from the segmented document. */
	public function updateDocument(nextOffsets:TextDocumentBuffer, nextWidth:Float,
			nextTextStyle:TextStyle, nextParagraphStyle:ParagraphStyle):Void {
		ensureLive();
		if (nextOffsets == null || nextWidth <= 0.0 || nextTextStyle == null || nextParagraphStyle == null)
			throw "Editor layout update arguments are invalid";
		var styleChanged = textStyle.font != nextTextStyle.font || textStyle.fontSize != nextTextStyle.fontSize
			|| textStyle.letterSpacing != nextTextStyle.letterSpacing || paragraphStyle.wrap != nextParagraphStyle.wrap
			|| paragraphStyle.alignment != nextParagraphStyle.alignment || paragraphStyle.lineHeight
			!= nextParagraphStyle.lineHeight || paragraphStyle.direction != nextParagraphStyle.direction
			|| paragraphStyle.tabWidth != nextParagraphStyle.tabWidth;
		// A viewport resize does not change chunk text or boundaries. Reflow the
		// retained layouts directly instead of slicing and regrouping the document.
		if (offsets == nextOffsets && documentRevision == nextOffsets.revision && !styleChanged) {
			if (width == nextWidth) return;
			for (record in paragraphs) {
				if (fitsWidth(record, nextWidth)) continue;
				record.setText(record.text, nextWidth, textStyle, paragraphStyle);
				record.renderRanges = null;
				record.hasRenderPackedRanges = false;
				record.rows = null;
			}
			width = nextWidth;
			clearRangeGeometryCache();
			recomputeMetrics(paragraphStyle.wrap != haxeon.ui.TextStyle.TextWrap.None);
			return;
		}
		textStyle = nextTextStyle;
		paragraphStyle = nextParagraphStyle;

		var previous = paragraphs;
		for (record in previous) record.reused = false;
		var reusable:Null<Map<String, Array<TextEditorParagraphRecord>>> = null;
		if (!styleChanged) {
			reusable = new Map();
			for (record in previous) {
				var records = reusable.get(record.text);
				if (records == null) {
					records = [];
					reusable.set(record.text, records);
				}
				records.push(record);
			}
		}
		var next:Array<TextEditorParagraphRecord> = [];
		var nextCount = chunkCount(nextOffsets);
		for (index in 0...nextCount) {
			var range = chunkRangeAt(nextOffsets, index);
			var paragraphText = nextOffsets.sliceCodepoints(range.start, range.end);
			var previousRecord = index < previous.length ? previous[index] : null;
			var record:Null<TextEditorParagraphRecord> = null;
			if (previousRecord != null && !previousRecord.reused && previousRecord.text == paragraphText
				&& fitsWidth(previousRecord, nextWidth) && !styleChanged) {
				record = previousRecord;
			} else if (reusable != null) {
				var matching = reusable.get(paragraphText);
				if (matching != null)
					while (matching.length > 0 && record == null) {
						var candidate:Null<TextEditorParagraphRecord> = matching.pop();
						if (candidate != null && fitsWidth(candidate, nextWidth) && !candidate.reused)
							record = candidate;
					}
			}
			if (record == null && previousRecord != null && !previousRecord.reused)
				record = previousRecord;
			if (record != null) {
				var textChanged = record.text != paragraphText;
				if (textChanged || !fitsWidth(record, nextWidth) || styleChanged) {
					record.setText(paragraphText, nextWidth, textStyle, paragraphStyle);
					record.renderRanges = null;
					record.hasRenderPackedRanges = false;
					record.rows = null;
				}
			} else {
				record = new TextEditorParagraphRecord(paragraphText, this);
			}
			record.reused = true;
			record.start = range.start;
			record.end = range.end;
			record.paragraphCount = chunkParagraphCount(nextOffsets, index);
			record.y = 0.0;
			record.height = 0.0;
			next.push(record);
		}
		for (record in previous)
			if (!record.reused)
				record.dispose();

		width = nextWidth;
		offsets = nextOffsets;
		documentRevision = nextOffsets.revision;
		paragraphLineCount = nextOffsets.paragraphCount();
		clearRangeGeometryCache();
		paragraphs = next;
		recomputeMetrics();
	}

	/** Replaces the text; `offsetMap` shares a document's buffer. */
	public function setText(value:String, ?offsetMap:TextDocumentBuffer):Void
		update(value, width, textStyle, paragraphStyle, offsetMap);

	/** Updates the affected chunk window while preserving all other boundaries.
	 * Chunks grow locally to the hard paragraph bound before being split.
	 */
	public function setTextAfterEdit(nextOffsets:TextDocumentBuffer,
			oldStart:Int, oldEnd:Int, newStart:Int, newEnd:Int,
			oldDocumentLength:Int):Void {
		ensureLive();
		if (nextOffsets == null)
			throw "Editor layout update requires a document";
		if (paragraphs.length == 0) {
			updateDocument(nextOffsets, width, textStyle, paragraphStyle);
			return;
		}
		var previous = paragraphs;
		var first = paragraphIndexAtOffsetIn(previous, oldStart, oldDocumentLength);
		var last = paragraphIndexAtOffsetIn(previous, oldEnd, oldDocumentLength);
		var delta = nextOffsets.codepointCount - oldDocumentLength;
		var firstOffset = previous[first].start;
		var lastOffset = clamp(previous[last].end + delta, firstOffset,
			nextOffsets.codepointCount);
		var firstParagraph = nextOffsets.paragraphIndexAtOffset(firstOffset);
		var lastParagraph = nextOffsets.paragraphIndexAtOffset(lastOffset);
		var result:Array<TextEditorParagraphRecord> = [];
		for (index in 0...first)
			result.push(previous[index]);
		var used:Array<TextEditorParagraphRecord> = [];
		var paragraph = firstParagraph;
		while (paragraph <= lastParagraph) {
			var remaining = lastParagraph - paragraph + 1;
			var chunksRemaining = remaining <= maximumParagraphsPerLayout
				? 1 : ((remaining + paragraphsPerLayout - 1) / paragraphsPerLayout).toInt();
			var chunkSize = ((remaining + chunksRemaining - 1) / chunksRemaining).toInt();
			var paragraphEnd = paragraph + chunkSize - 1;
			var chunkStart:Int = paragraph == firstParagraph
				? firstOffset : nextOffsets.paragraphRangeAtIndex(paragraph).start;
			var chunkEnd:Int = paragraphEnd == lastParagraph
				? lastOffset : nextOffsets.paragraphRangeAtIndex(paragraphEnd).end;
			var chunkText = nextOffsets.sliceCodepoints(chunkStart, chunkEnd);
			var record:Null<TextEditorParagraphRecord> = null;
			for (index in first...(last + 1)) {
				var candidate = previous[index];
				if (!containsRecord(used, candidate) && candidate.text == chunkText) {
					record = candidate;
					break;
				}
			}
			if (record == null)
				for (index in first...(last + 1)) {
					var candidate = previous[index];
					if (!containsRecord(used, candidate)) {
						record = candidate;
						break;
					}
				}
			if (record == null)
				record = new TextEditorParagraphRecord(chunkText, this);
			else if (record.text != chunkText) {
				// Keep only source-mapped prefix/suffix portions. Repartitioned
				// boundaries may change both ends of a chunk, so the middle
				// replacement includes any newly assigned neighboring text.
				var prefix = record.start == chunkStart ? clamp(oldStart.min(newStart) - chunkStart, 0,
					(record.end - record.start).min(chunkEnd - chunkStart)) : 0;
				var suffix = record.end + delta == chunkEnd
					? (record.end - oldEnd.max(record.start)).min(chunkEnd - newEnd.max(chunkStart)) : 0;
				suffix = clamp(suffix, 0, (record.end - record.start - prefix).min(chunkEnd - chunkStart - prefix));
				record.editText(prefix, record.end - record.start - suffix,
					nextOffsets.sliceCodepoints(chunkStart + prefix, chunkEnd - suffix), chunkText);
				record.renderRanges = null;
				record.hasRenderPackedRanges = false;
				record.rows = null;
			}
			// A group laid out at an older width while that could not matter must match the editor's once it can.
			if (!fitsWidth(record, width)) {
				record.setText(record.text, width, textStyle, paragraphStyle);
				record.renderRanges = null;
				record.hasRenderPackedRanges = false;
				record.rows = null;
			}
			used.push(record);
			record.start = chunkStart;
			record.end = chunkEnd;
			record.paragraphCount = paragraphEnd - paragraph + 1;
			result.push(record);
			paragraph = paragraphEnd + 1;
		}
		for (index in first...(last + 1)) {
			var record = previous[index];
			if (!containsRecord(used, record))
				record.dispose();
		}
		for (index in last + 1...previous.length) {
			var record = previous[index];
			record.start += delta;
			record.end += delta;
			result.push(record);
		}
		offsets = nextOffsets;
		documentRevision = nextOffsets.revision;
		paragraphLineCount = nextOffsets.paragraphCount();
		clearRangeGeometryCache();
		paragraphs = result;
		recomputeMetrics();
	}

	/** The size of the laid-out text. */
	public function measure():TextMetrics
		return new TextMetrics(0.0, 0.0, contentWidth, contentHeight);

	/** First visual caret of a logical paragraph, using retained shaping geometry. */
	public function paragraphCaret(index:Int):TextCaret {
		ensureLive();
		if (index < 0 || index >= paragraphLineCount) throw "Paragraph index out of bounds";
		return caretAt(offsets.paragraphRangeAtIndex(index).start, 0);
	}

	/** Resolved visual rows, including wrapped continuations and the final empty row.
	 * Offsets are absolute codepoints and contiguous; vertical bounds are in document coordinates.
	 */
	public function visualRows():Array<{start:Int, end:Int, top:Float, bottom:Float}> {
		ensureLive();
		var rows:Array<{start:Int, end:Int, top:Float, bottom:Float}> = [];
		for (record in paragraphs) {
			// Each paragraph's rows are measured once per layout of it, so an edit re-measures only what it touched.
			// Estimated rows are kept like measured ones, until the group is shaped or the row height they used changes.
			var cached = record.rows;
			var local:Array<TextEditorParagraphRow>;
			if (cached != null && (record.laidOut || record.rowsHeight == estimatedRowHeight))
				local = cached;
			else {
				local = record.laidOut ? measureRows(record) : estimatedRows(record);
				record.rows = local;
				record.rowsHeight = estimatedRowHeight;
			}
			for (index in 0...local.length - 1) {
				var row = local[index];
				rows.push({
					start: record.start + row.start,
					end: record.start + row.end,
					top: record.y + row.top,
					bottom: record.y + row.bottom
				});
			}
			// The empty row after the paragraph's last character, unless that character's row already reaches it.
			var caret = local[local.length - 1];
			var top = record.y + caret.top;
			if (rows.length == 0 || top >= rows[rows.length - 1].bottom - 0.01)
				rows.push({start: record.end, end: record.end, top: top, bottom: record.y + caret.bottom});
		}
		// Rows are contiguous: each ends where the next begins. A line's range stops before the newline that ends a
		// layout's text but not one inside it, so without this a row's end would depend on how paragraphs are grouped.
		for (index in 0...rows.length - 1)
			rows[index].end = rows[index + 1].start;
		return rows;
	}

	/** The rows a group not yet shaped is estimated to have: one per paragraph, the caret after its end on the last. */
	function estimatedRows(record:TextEditorParagraphRecord):Array<TextEditorParagraphRow> {
		var rows:Array<TextEditorParagraphRow> = [];
		var first = offsets.paragraphIndexAtOffset(record.start);
		for (index in 0...record.paragraphCount) {
			var range = offsets.paragraphRangeAtIndex(first + index);
			rows.push(new TextEditorParagraphRow(range.start - record.start, range.end - record.start,
				index * estimatedRowHeight, (index + 1) * estimatedRowHeight));
		}
		var last = rows[rows.length - 1];
		var length = record.end - record.start;
		rows.push(new TextEditorParagraphRow(length, length, last.top, last.bottom));
		return rows;
	}

	/** A paragraph's visual rows relative to its own start and top, followed by the row of a caret after its end. */
	function measureRows(record:TextEditorParagraphRecord):Array<TextEditorParagraphRow> {
		var rows:Array<TextEditorParagraphRow> = [];
		var length = record.end - record.start;
		var records = record.layout.lineRectBuffer(0, length, -1.0e30, 1.0e30);
		var lineCount = (records.length / TextLayout.lineRectRecordBytes).toInt();
		if (paragraphStyle.wrap == haxeon.ui.TextStyle.TextWrap.None && lineCount == record.paragraphCount
			&& lineCount > 0) {
			var firstParagraph = offsets.paragraphIndexAtOffset(record.start);
			if (offsets.paragraphRangeAtIndex(firstParagraph).start == record.start) {
				var rowStart = 0;
				for (index in 0...lineCount) {
					var rect = TextLayout.lineRectAt(records, index * TextLayout.lineRectRecordBytes);
					var rowEnd = index + 1 < lineCount
						? offsets.paragraphRangeAtIndex(firstParagraph + index + 1).start - record.start
						: length;
					rows.push(new TextEditorParagraphRow(rowStart, rowEnd, rect.y, rect.y + rect.height));
					rowStart = rowEnd;
				}
				var last = record.layout.caretAt(length, 0);
				rows.push(new TextEditorParagraphRow(length, length, last.y + last.ascender.min(last.descender),
					last.y + last.ascender.max(last.descender)));
				return rows;
			}
		}
		for (index in 0...lineCount) {
			var rect = TextLayout.lineRectAt(records, index * TextLayout.lineRectRecordBytes);
			var hit = record.layout.hitTest(rect.x + rect.width / 2, rect.y + rect.height / 2);
			var range = record.layout.lineRangeAt(hit.offset);
			rows.push(new TextEditorParagraphRow(range.start, range.end, rect.y, rect.y + rect.height));
		}
		// Match visualRows()'s contiguity invariant: lineRangeAt stops before a trailing line break at the end of a
		// layout's text, so normalize each row's end up to the next row's start (or `length` for the final row).
		for (index in 0...rows.length) {
			var nextStart = index + 1 < rows.length ? rows[index + 1].start : length;
			if (rows[index].end < nextStart)
				rows[index] = new TextEditorParagraphRow(rows[index].start, nextStart, rows[index].top,
					rows[index].bottom);
		}
		var last = record.layout.caretAt(length, 0);
		rows.push(new TextEditorParagraphRow(length, length, last.y + last.ascender.min(last.descender),
			last.y + last.ascender.max(last.descender)));
		return rows;
	}

	/** Whether a paragraph group's layout is right for `nextWidth`. A layout depends on width only through wrapping or
		through alignment against its right edge (centered, end, or start in right-to-left text); otherwise a width
		change leaves it as it is, and a document laid out once is not shaped again as its widest line grows. */
	function fitsWidth(record:TextEditorParagraphRecord, nextWidth:Float):Bool {
		if (!record.laidOut || record.layout.width == nextWidth)
			return true;
		if (paragraphStyle.wrap != haxeon.ui.TextStyle.TextWrap.None
			|| paragraphStyle.alignment != haxeon.ui.TextStyle.TextAlignment.Start)
			return false;
		return switch paragraphStyle.direction {
			case haxeon.ui.TextStyle.TextDirection.Ltr: true;
			case haxeon.ui.TextStyle.TextDirection.Rtl: false;
			case _: !record.hasRightToLeftText();
		};
	}

	/** Logical paragraph containing a vertical position in the shaped document. */
	public function paragraphIndexAtY(y:Float):Int {
		ensureLive();
		return offsets.paragraphIndexAtOffset(hitTest(0.0, y).offset);
	}

	/** Measures this retained content against the constraints of a Custom node. */
	public function measureForConstraints(constraints:LayoutMeasureConstraints):LayoutMeasureResult {
		ensureLive();
		if (constraints == null || constraints.maxWidth < constraints.minWidth
			|| constraints.maxHeight < constraints.minHeight)
			throw "Editor layout constraints are invalid";
		var measured = measure();
		var measuredWidth = measured.width.max(constraints.minWidth);
		if (constraints.maxWidth.isFinite())
			measuredWidth = measuredWidth.min(constraints.maxWidth);
		var measuredHeight = measured.height.max(constraints.minHeight);
		if (constraints.maxHeight.isFinite())
			measuredHeight = measuredHeight.min(constraints.maxHeight);
		var baseline = firstBaseline;
		var measuredHasBaseline = hasBaseline && baseline.isFinite() && baseline >= 0.0
			&& baseline <= measuredHeight;
		if (!measuredHasBaseline && paragraphs.length > 0 && paragraphs[0].height > 0.0) {
			var firstCaret = paragraphs[0].layout.caretAt(0, 0);
			baseline = firstCaret.y;
			measuredHasBaseline = baseline.isFinite() && baseline >= 0.0 && baseline <= measuredHeight;
		}
		return new LayoutMeasureResult(measuredWidth, measuredHeight, baseline, measuredHasBaseline);
	}

	/** Whitespace is a paint-only decoration; source offsets and shaping stay unchanged. */
	public function paintWhitespace(canvas:Canvas, mode:String, selections:Array<TextSelection>,
			color:Color, selectedColor:Color, minY:Float, maxY:Float, minX:Float, maxX:Float):Void {
		if (mode == "off") return;
		var ranges = [for (selection in selections) if (selection.anchor != selection.focus)
			{
				start: selection.anchor.min(selection.focus),
				end: selection.anchor.max(selection.focus)
			}];
		ranges.sort((a, b) -> a.start - b.start);
		var merged:Array<{start:Int, end:Int}> = [];
		for (range in ranges) {
			if (merged.length > 0 && merged[merged.length - 1].end >= range.start)
				merged[merged.length - 1].end = merged[merged.length - 1].end.max(range.end);
			else merged.push(range);
		}
		if (mode != "all" && merged.length == 0) return;
		var dots = [new haxeon.ui.Path.PathBuilder(), new haxeon.ui.Path.PathBuilder()];
		var arrows = [new haxeon.ui.Path.PathBuilder(), new haxeon.ui.Path.PathBuilder()];
		var dotCounts = [0, 0], arrowCounts = [0, 0];
		var rangeIndex = 0;
		var low = 0, high = paragraphs.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (paragraphs[middle].y + paragraphs[middle].height <= minY) low = middle + 1;
			else high = middle;
		}
		for (index in low...paragraphs.length) {
			var record = paragraphs[index];
			if (record.y >= maxY) break;
			var visibleTop = (minY - record.y).max(0);
			var visibleBottom = record.height.min(maxY - record.y);
			var a = record.layout.hitTest(0, visibleTop).offset;
			var b = record.layout.hitTest(width, visibleTop).offset;
			var c = record.layout.hitTest(0, visibleTop.max(visibleBottom - 0.01)).offset;
			var d = record.layout.hitTest(width, visibleTop.max(visibleBottom - 0.01)).offset;
			var first = (a.min(b).min(c.min(d)) - 2).max(0);
			var last = (record.end - record.start).min(a.max(b).max(c.max(d)) + 2);
			for (token in record.whitespaceTokens()) {
				if (token.end <= first) continue;
				if (token.start >= last) break;
				// Ordinary selections expose indentation without adding line-ending glyphs.
				if (token.kind == 2 && mode != "all") continue;
				var absolute = record.start + token.start;
				while (rangeIndex < merged.length && merged[rangeIndex].end <= absolute) rangeIndex++;
				var selected = rangeIndex < merged.length && merged[rangeIndex].start < record.start + token.end;
				if (mode != "all" && !selected) continue;
				var caret = record.layout.caretAt(token.start, 0);
				var top = record.y + caret.y + caret.ascender.min(caret.descender);
				var height = (caret.descender - caret.ascender).abs();
				var left = caret.x, right = caret.x;
				if (token.kind == 2) {
					var rects = record.layout.selectionRects(new TextPosition(token.start, 0),
						new TextPosition(token.end, 0));
					if (rects.length == 0) continue;
					left = rects[0].x;
					right = left + (textStyle.fontSize * 0.6).max(7);
				} else {
					var endCaret = record.layout.caretAt(token.end, 0);
					left = caret.x.min(endCaret.x);
					right = caret.x.max(endCaret.x);
				}
				if (top + height <= minY || top >= maxY || right < minX || left > maxX) continue;
				var target = selected ? 1 : 0;
				var y = top + height * 0.55;
				if (token.kind == 0) {
					var diameter = (textStyle.fontSize * 0.1).max(1.2);
					dots[target].roundRect((left + right - diameter) / 2, y - diameter / 2, diameter, diameter,
						diameter / 2);
					dotCounts[target]++;
				} else {
					var padding = token.kind == 2 ? 0.0 : ((right - left) * 0.15).min(2);
					var from = left + padding, to = right - padding;
					if (token.kind == 1) {
						// A tab's geometry owns its full advance; the symbol remains compact.
						var markerWidth = (to - from).min(textStyle.fontSize * 0.5);
						var center = (left + right) / 2;
						from = center - markerWidth / 2;
						to = center + markerWidth / 2;
					}
					var size = (textStyle.fontSize * (token.kind == 2 ? 0.2 : 0.14)).min((to - from) * 0.3);
					if (size <= 0) continue;
					var path = arrows[target];
					if (token.kind == 2) {
						path.moveTo(to, y - textStyle.fontSize * 0.4).lineTo(to, y).lineTo(from, y);
						path.moveTo(from + size, y - size).lineTo(from, y).lineTo(from + size, y + size);
					} else {
						path.moveTo(from, y).lineTo(to, y);
						path.moveTo(to - size, y - size).lineTo(to, y).lineTo(to - size, y + size);
					}
					arrowCounts[target]++;
				}
			}
		}
		for (index in 0...2) {
			var ink = index == 1 ? selectedColor : color;
			if (dotCounts[index] > 0) canvas.fillTransient(dots[index].build(), ink);
			if (arrowCounts[index] > 0) canvas.strokeTransient(arrows[index].build(), ink,
				(textStyle.fontSize / 18).max(0.7));
		}
	}

	/** Paints retained paragraphs intersecting the visible document range. */
	public function paint(canvas:Canvas, color:Color, minY:Float = 0.0,
			maxY:Float = 1.0e30, minX:Float = 0.0, maxX:Float = 1.0e30,
			includeBackground:Bool = true):Void {
		ensureLive();
		if (canvas == null)
			throw "Editor layout paint arguments are invalid";
		if (includeBackground)
			paintDecorations(canvas, true, minY, maxY, minX, maxX);
		var low = 0;
		var high = paragraphs.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			var candidate = paragraphs[middle];
			if (candidate.y + candidate.height <= minY)
				low = middle + 1;
			else
				high = middle;
		}
		for (index in low...paragraphs.length) {
			var record = paragraphs[index];
			if (record.y >= maxY)
				break;
			if (!record.text.isEmpty()) {
				var previous = record.renderColor;
				if (previous == null || !haxeon.Equality.equals(previous, color)) {
					record.layout.setColor(color);
					record.renderColor = color;
				}
				applyForegroundRanges(record);
				canvas.drawText(record.layout, 0.0, record.y);
			}
		}
		paintDecorations(canvas, false, minY, maxY, minX, maxX);
	}

	/** Paints one decoration layer using cached measured range geometry. */
	public function paintDecorations(canvas:Canvas, behindText:Bool, minY:Float, maxY:Float,
			minX:Float, maxX:Float):Void {
		ensureLive();
		// Keep one provider for this layer even if a callback replaces the widget's provider.
		var provider = decorationProvider;
		if (provider == null)
			return;
		var low = 0;
		var high = paragraphs.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			var candidate = paragraphs[middle];
			if (candidate.y + candidate.height <= minY)
				low = middle + 1;
			else
				high = middle;
		}
		for (index in low...paragraphs.length) {
			var record = paragraphs[index];
			if (record.y + record.height <= minY)
				continue;
			if (record.y >= maxY)
				break;
			var recordLimit = index + 1 < paragraphs.length ? paragraphs[index + 1].start : record.end;
			var values = provider(record.start, recordLimit);
			if (values == null)
				throw "Text decoration provider returned null";
			for (value in values) {
				if (value == null || value.end > offsets.codepointCount)
					throw "Text decoration is outside the document";
				var isBackground = value.kind == Background || value.kind == WholeLineBackground;
				if (isBackground != behindText)
					continue;
				if (value.start == value.end) {
					if (value.start < record.start || value.start > record.end
						|| (value.start == record.end && record.end < offsets.codepointCount))
						continue;
				} else if (value.end <= record.start || value.start >= recordLimit)
					continue;
				var rects = value.rectangles(this, minY.max(record.y),
					maxY.min(record.y + record.height));
				value.paint(canvas, rects, minX, maxX);
			}
		}
	}

	/**
		Where an underline from `start` to `end` (document code points) goes: one rectangle per visual row between
		`minY` and `maxY`, from the carets at the ends of the row's part, as `selectionRangeRects` would merge its
		grapheme rectangles. Two caret queries per row instead of two per grapheme: an edit drops the grapheme geometry
		of its whole paragraph group, so underlines avoid re-querying every grapheme. Null where rows can be ambiguous
		or not left to right (wrapping, right-to-left text) or a group is not shaped: callers fall back to
		`selectionRangeRects`.
	**/
	@:allow(haxeon.ui.widgets.text.TextDecoration)
	internal function underlineRects(start:Int, end:Int, minY:Float, maxY:Float):Null<Array<Rect>> {
		ensureLive();
		if (paragraphStyle.wrap != haxeon.ui.TextStyle.TextWrap.None
			|| paragraphStyle.direction == haxeon.ui.TextStyle.TextDirection.Rtl
			|| !minY.isFinite() || !maxY.isFinite() || maxY < minY)
			return null;
		var first = clamp(start, 0, offsets.codepointCount), last = clamp(end, 0, offsets.codepointCount);
		var result:Array<Rect> = [];
		if (last <= first)
			return result;
		var low = 0;
		var high = paragraphs.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (paragraphs[middle].y + paragraphs[middle].height <= minY)
				low = middle + 1;
			else
				high = middle;
		}
		for (index in low...paragraphs.length) {
			var record = paragraphs[index];
			if (record.y >= maxY || record.start >= last)
				break;
			var recordLimit = index + 1 < paragraphs.length ? paragraphs[index + 1].start : record.end;
			if (recordLimit <= first)
				continue;
			if (!record.laidOut || record.hasRightToLeftText())
				return null;
			var rows = record.rows == null ? (record.rows = measureRows(record)) : record.rows;
			var localLength = record.end - record.start;
			var localLimit = recordLimit - record.start;
			var localFirst = first - record.start, localLast = last - record.start;
			var trailingRowIndex = -1;
			var endsWithCr = false;
			if (localLimit > localLength && rows.length > 0) {
				var sentinel = rows[rows.length - 1];
				endsWithCr = record.endsWithCr;
				var attachToPrevious = rows.length >= 2 && (sentinel.top < rows[rows.length - 2].bottom - 0.01
					|| (endsWithCr && sentinel.start == localLength && sentinel.end == localLength));
				trailingRowIndex = attachToPrevious ? rows.length - 2 : rows.length - 1;
			}
			var searchEnd = trailingRowIndex >= 0 ? trailingRowIndex + 1 : rows.length;
			var rowLow = 0;
			var rowHigh = searchEnd;
			while (rowLow < rowHigh) {
				var rowMid = (rowLow + rowHigh) >> 1;
				var midEnd = rowMid == trailingRowIndex ? localLimit : rows[rowMid].end;
				if (midEnd <= localFirst)
					rowLow = rowMid + 1;
				else
					rowHigh = rowMid;
			}
			for (rowIndex in rowLow...searchEnd) {
				var row = rows[rowIndex];
				if (row.start >= localLast || record.y + row.top >= maxY)
					break;
				var rowEnd = rowIndex == trailingRowIndex ? localLimit : row.end;
				var a = localFirst > row.start ? localFirst : row.start;
				var b = localLast < rowEnd ? localLast : rowEnd;
				if (b <= a || record.y + row.bottom <= minY)
					continue;
				var startCaret = record.layout.caretAt(a >= localLength && endsWithCr
					? record.layout.previousGrapheme(localLength) : a, 0);
				if (startCaret.direction == haxeon.ui.TextStyle.TextDirection.Rtl)
					return null;
				var endCaret:TextCaret;
				var lineBreakOnly = false;
				if (b > localLength) {
					// The chunk-boundary line break sits between `record.end` and the next chunk's start.
					if (a >= localLength) {
						lineBreakOnly = true;
						endCaret = startCaret;
					} else {
						endCaret = record.layout.caretAt(localLength, 0);
						if ((endCaret.y - startCaret.y).abs() > 0.5) {
							var before = record.layout.previousGrapheme(localLength);
							if (before <= a)
								lineBreakOnly = true;
							else
								endCaret = record.layout.caretAt(before, 0);
						} else if ((endCaret.x - startCaret.x).abs() <= 0.01) {
							// e.g. a zero-width CR immediately before the chunk-boundary LF.
							lineBreakOnly = true;
						}
					}
				} else {
					endCaret = record.layout.caretAt(b, 0);
					// A row ends after its line break, where the caret is at the start of the next row: end the part at the
					// break's leading edge instead.
					if ((b == rowEnd || b == row.end) && (endCaret.y - startCaret.y).abs() > 0.5) {
						var before = record.layout.previousGrapheme(b);
						if (before <= a)
							lineBreakOnly = true;
						else
							endCaret = record.layout.caretAt(before, 0);
					}
				}
				if (lineBreakOnly) {
					// A decoration covering only the row's line break has no text before it: emit a compact marker
					// at the break's leading edge (matching native selection line-break markers) so EOL diagnostics show.
					var startTopX = startCaret.x + startCaret.ascender * startCaret.slope;
					var startBottomX = startCaret.x + startCaret.descender * startCaret.slope;
					var left = startTopX.min(startBottomX);
					var right = startTopX.max(startBottomX) + (textStyle.fontSize * 0.25).max(1.0);
					var top = startCaret.y + startCaret.ascender;
					var bottom = startCaret.y + startCaret.descender;
					if (left.isFinite() && top.isFinite() && right.isFinite() && bottom.isFinite() && right > left
						&& bottom > top)
						result.push(new Rect(left, top + record.y, right - left, bottom - top));
					continue;
				}
				if (endCaret.direction == haxeon.ui.TextStyle.TextDirection.Rtl)
					return null;
				var startTopX = startCaret.x + startCaret.ascender * startCaret.slope;
				var startBottomX = startCaret.x + startCaret.descender * startCaret.slope;
				var endTopX = endCaret.x + endCaret.ascender * endCaret.slope;
				var endBottomX = endCaret.x + endCaret.descender * endCaret.slope;
				var left = startTopX.min(startBottomX).min(endTopX.min(endBottomX));
				var right = startTopX.max(startBottomX).max(endTopX.max(endBottomX));
				var top = (startCaret.y + startCaret.ascender).min(endCaret.y + endCaret.ascender);
				var bottom = (startCaret.y + startCaret.descender).max(endCaret.y + endCaret.descender);
				if (left.isFinite() && top.isFinite() && right.isFinite() && bottom.isFinite() && right > left
					&& bottom > top)
					result.push(new Rect(left, top + record.y, right - left, bottom - top));
			}
		}
		return result;
	}

	/** Whole-line decoration geometry from indexed visual rows in the viewport. */
	public function wholeLineRects(start:Int, end:Int, minY:Float, maxY:Float):Array<Rect> {
		ensureLive();
		if (start < 0 || end < start || end > offsets.codepointCount || maxY < minY)
			throw "Whole-line range is outside the document";
		var result:Array<Rect> = [];
		var low = 0;
		var high = paragraphs.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (paragraphs[middle].y + paragraphs[middle].height <= minY)
				low = middle + 1;
			else
				high = middle;
		}
		for (index in low...paragraphs.length) {
			var record = paragraphs[index];
			if (record.y >= maxY || record.start >= end)
				break;
			if (record.y + record.height <= minY || record.end <= start)
				continue;
			var localStart = start.max(record.start) - record.start;
			var localEnd = end.min(record.end) - record.start;
			var records = record.layout.lineRectBuffer(localStart, localEnd,
				minY - record.y, maxY - record.y);
			var lineCount = (records.length / TextLayout.lineRectRecordBytes).toInt();
			for (lineIndex in 0...lineCount) {
				var rect = TextLayout.lineRectAt(records, lineIndex * TextLayout.lineRectRecordBytes);
				result.push(new Rect(0.0, record.y + rect.y, width, rect.height));
			}
		}
		return result;
	}

	function applyForegroundRanges(record:TextEditorParagraphRecord):Void {
		var bufferProvider = colorRangeBufferProvider;
		if (bufferProvider != null) {
			applyPackedForegroundRanges(record, bufferProvider);
			return;
		}
		var provider = colorRangeProvider;
		var previous = record.renderRanges;
		if (provider == null) {
			var previousPacked = record.renderPackedRanges;
			var hadPacked = record.hasRenderPackedRanges && previousPacked != null && previousPacked.length > 0;
			if ((previous != null && previous.length > 0) || hadPacked) {
				scratchColorBuffer.truncate(0);
				record.layout.setColorRangesPacked(scratchColorBuffer);
			}
			record.renderRanges = null;
			record.hasRenderPackedRanges = false;
			return;
		}
		record.hasRenderPackedRanges = false;
		var supplied = provider(record.start, record.end);
		if (supplied == null)
			throw "Text foreground provider returned null";
		var recordStart = record.start;
		var recordEnd = record.end;
		var previousEnd = 0;
		var changed = previous == null;
		var matched = 0;
		for (range in supplied) {
			if (range == null || range.start < previousEnd)
				throw "Text foreground ranges must be sorted and disjoint";
			previousEnd = range.end;
			var start = range.start.max(recordStart);
			var end = range.end.min(recordEnd);
			if (start < end) {
				if (!changed && previous != null) {
					if (matched >= previous.length) {
						changed = true;
					} else {
						var before = previous[matched];
						if (before.start != start - recordStart || before.end != end - recordStart
							|| !haxeon.Equality.equals(before.color, range.color))
							changed = true;
					}
				}
				matched++;
			}
		}
		if (!changed && previous != null && matched == previous.length)
			return;
		var ranges:Array<TextColorRange> = [];
		for (range in supplied) {
			var start = range.start.max(recordStart);
			var end = range.end.min(recordEnd);
			if (start < end) {
				if (recordStart == 0 && start == range.start && end == range.end)
					ranges.push(range);
				else
					ranges.push(new TextColorRange(start - recordStart, end - recordStart, range.color));
			}
		}
		record.layout.setColorRanges(ranges);
		record.renderRanges = ranges;
	}

	function applyPackedForegroundRanges(record:TextEditorParagraphRecord,
			provider:(Int, Int, Array<Int>) -> Void):Void {
		record.renderRanges = null;
		var buffer = scratchColorBuffer;
		buffer.truncate(0);
		var recordStart = record.start;
		var recordEnd = record.end;
		provider(recordStart, recordEnd, buffer);
		var suppliedLength = buffer.length;
		if (suppliedLength % 3 != 0) {
			buffer.truncate(0);
			throw "Packed text foreground ranges must contain (start, end, rgba32) triplets";
		}
		var previousEnd = 0;
		var writePos = 0;
		var readPos = 0;
		while (readPos < suppliedLength) {
			var rangeStart = buffer[readPos];
			var rangeEnd = buffer[readPos + 1];
			var rgba32 = buffer[readPos + 2];
			if (rangeStart < previousEnd || rangeEnd <= rangeStart) {
				buffer.truncate(0);
				throw "Text foreground ranges must be sorted and disjoint";
			}
			previousEnd = rangeEnd;
			var start = rangeStart > recordStart ? rangeStart : recordStart;
			var end = rangeEnd < recordEnd ? rangeEnd : recordEnd;
			if (start < end) {
				buffer[writePos] = start - recordStart;
				buffer[writePos + 1] = end - recordStart;
				buffer[writePos + 2] = rgba32;
				writePos += 3;
			}
			readPos += 3;
		}
		buffer.truncate(writePos);
		var cached = record.renderPackedRanges;
		var changed = !record.hasRenderPackedRanges || cached == null || cached.length != writePos;
		if (!changed && cached != null) {
			for (index in 0...writePos) {
				if (cached[index] != buffer[index]) {
					changed = true;
					break;
				}
			}
		}
		if (!changed) {
			buffer.truncate(0);
			return;
		}
		record.layout.setColorRangesPacked(buffer);
		var target:Array<Int>;
		if (cached == null) {
			target = [];
			record.renderPackedRanges = target;
		} else {
			target = cached;
		}
		var targetLength = target.length;
		for (index in 0...writePos) {
			if (index < targetLength)
				target[index] = buffer[index];
			else
				target.push(buffer[index]);
		}
		if (target.length > writePos)
			target.truncate(writePos);
		record.hasRenderPackedRanges = true;
		buffer.truncate(0);
	}

	/** The text position at the point (`x`, `y`), in the layout's coordinates. */
	public function hitTest(x:Float, y:Float):TextPosition {
		ensureLive();
		if (paragraphs.length == 0)
			return new TextPosition(0, 0);
		// Blank space below the document selects its end, independently of
		// horizontal position. Within the last line, retain normal hit testing.
		if (y >= contentHeight)
			return new TextPosition(offsets.codepointCount, 0);
		var record = paragraphAtY(y);
		var hit = record.layout.hitTest(x, y - record.y);
		return new TextPosition(clamp(hit.offset + record.start, record.start, record.end), hit.affinity);
	}

	/** The codepoint offset a text position is at. */
	public function offsetFromPosition(position:TextPosition):Int {
		ensureLive();
		if (position == null)
			throw "Text position cannot be null";
		var record = paragraphAtOffset(position.offset);
		return clamp(record.layout
			.offsetFromPosition(new TextPosition(clamp(position.offset - record.start, 0, record.end - record.start),
			position.affinity)) + record.start, record.start, record.end);
	}

	/** Where the caret at `position` is drawn. */
	public function caret(position:TextPosition):TextCaret {
		ensureLive();
		if (position == null)
			throw "Text position cannot be null";
		return caretAt(position.offset, position.affinity);
	}

	@:allow(haxeon.ui.widgets.text.TextField)
	@:allow(haxeon.ui.widgets.text.TextEditorState)
	@:allow(haxeon.ui.widgets.text.TextDecoration)
	function caretAt(offset:Int, affinity:Int):TextCaret {
		ensureLive();
		var record = paragraphAtOffset(offset);
		var local = clamp(offset - record.start, 0, record.end - record.start);
		var value = record.layout.caretAt(local, affinity);
		return new TextCaret(value.x, value.y + record.y, value.ascender, value.descender,
			value.slope, value.direction);
	}

	/** The rectangles a selection from `start` to `end` covers. */
	public function selectionRects(start:TextPosition, end:TextPosition,
			minY:Float = -1.0e30, maxY:Float = 1.0e30):Array<Rect> {
		ensureLive();
		if (start == null || end == null)
			throw "Text selection endpoints cannot be null";
		if (!minY.isFinite() || !maxY.isFinite() || maxY < minY)
			throw "Text selection geometry bounds are invalid";
		// Hits identify glyph edges, not necessarily logical insertion offsets.
		// Order the resolved offsets while keeping each affinity with its glyph.
		var startOffset = offsetFromPosition(start), endOffset = offsetFromPosition(end);
		var forward = startOffset <= endOffset;
		var firstPosition = forward ? start : end;
		var lastPosition = forward ? end : start;
		var first = forward ? startOffset : endOffset;
		var last = forward ? endOffset : startOffset;
		if (first == last)
			return [];
		var result:Array<Rect> = [];
		var low = 0;
		var high = paragraphs.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (paragraphs[middle].y + paragraphs[middle].height <= minY)
				low = middle + 1;
			else
				high = middle;
		}
		for (index in low...paragraphs.length) {
			var record = paragraphs[index];
			if (record.y >= maxY) break;
			var localStart:Int = first > record.start ? first : record.start;
			var localEnd:Int = last < record.end ? last : record.end;
			if (localEnd <= localStart)
				continue;
			// Interior paragraphs use canonical insertion edges. Only the paragraph
			// containing an original endpoint may interpret that endpoint's affinity.
			var useFirstPosition = localStart == first && firstPosition.offset >= record.start
				&& firstPosition.offset < record.end;
			var useLastPosition = localEnd == last && lastPosition.offset >= record.start
				&& lastPosition.offset <= record.end;
			for (rect in record.layout
				.selectionRects(new TextPosition((useFirstPosition ? firstPosition.offset : localStart) - record.start,
				useFirstPosition ? firstPosition.affinity : 0),
				new TextPosition((useLastPosition ? lastPosition.offset : localEnd) - record.start,
				useLastPosition ? lastPosition.affinity : 0)))
				if (rect.y + record.y < maxY && rect.y + record.y + rect.height > minY)
					result.push(new Rect(rect.x, rect.y + record.y, rect.width, rect.height));
		}
		return result;
	}

	/** Returns shaped grapheme rectangles paired with absolute document ranges. */
	public function selectionRangeRects(start:TextPosition, end:TextPosition,
			minY:Float = -1.0e30, maxY:Float = 1.0e30):Array<TextRangeRect> {
		ensureLive();
		if (start == null || end == null)
			throw "Text selection endpoints cannot be null";
		if (!minY.isFinite() || !maxY.isFinite() || maxY < minY)
			throw "Text selection geometry bounds are invalid";
		var startOffset = offsetFromPosition(start), endOffset = offsetFromPosition(end);
		var forward = startOffset <= endOffset;
		var firstPosition = forward ? start : end;
		var lastPosition = forward ? end : start;
		var first = clamp(forward ? startOffset : endOffset, 0, offsets.codepointCount);
		var last = clamp(forward ? endOffset : startOffset, 0, offsets.codepointCount);
		var firstAffinity = firstPosition.affinity;
		var lastAffinity = lastPosition.affinity;
		if (first == last)
			return [];
		for (entry in rangeGeometryCache)
			if (entry.start == firstPosition.offset && entry.end == lastPosition.offset && entry.startAffinity
				== firstAffinity && entry.endAffinity == lastAffinity && entry.minY == minY && entry.maxY == maxY)
				return entry.rectangles.copy();
		var result:Array<TextRangeRect> = [];
		var low = 0;
		var high = paragraphs.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (paragraphs[middle].y + paragraphs[middle].height <= minY)
				low = middle + 1;
			else
				high = middle;
		}
		for (index in low...paragraphs.length) {
			var record = paragraphs[index];
			if (record.y >= maxY)
				break;
			var localStart = first > record.start ? first : record.start;
			var localEnd = last < record.end ? last : record.end;
			if (localEnd <= localStart)
				continue;
			if (minY > record.y || maxY < record.y + record.height) {
				var visibleTop = (minY - record.y).max(0.0);
				var visibleBottom = record.height.min(maxY - record.y);
				if (visibleBottom <= visibleTop)
					continue;
				var sampleTop = visibleBottom.min(visibleTop + 1.0);
				var sampleBottom = visibleTop.max(visibleBottom - 1.0);
				var topLeft = record.layout.hitTest(0.0, sampleTop).offset;
				var topRight = record.layout.hitTest(width, sampleTop).offset;
				var bottomLeft = record.layout.hitTest(0.0, sampleBottom).offset;
				var bottomRight = record.layout.hitTest(width, sampleBottom).offset;
				var visibleStart = clamp(topLeft.min(topRight).min(bottomLeft.min(bottomRight)), 0,
					record.end - record.start);
				var visibleEnd = clamp(topLeft.max(topRight).max(bottomLeft.max(bottomRight)), 0,
					record.end - record.start);
				for (_ in 0...2) {
					if (visibleStart > 0)
						visibleStart = record.layout.previousGrapheme(visibleStart);
					if (visibleEnd < record.end - record.start)
						visibleEnd = record.layout.nextGrapheme(visibleEnd);
				}
				var clippedStart = record.start + visibleStart;
				var clippedEnd = record.start + visibleEnd;
				if (localStart < clippedStart)
					localStart = clippedStart;
				if (localEnd > clippedEnd)
					localEnd = clippedEnd;
			}
			if (localEnd <= localStart)
				continue;
			// An affinity endpoint can belong to the preceding chunk while its logical
			// insertion offset starts this one. Use this chunk's canonical edge then.
			var useFirstPosition = localStart == first && firstPosition.offset >= record.start
				&& firstPosition.offset < record.end;
			var useLastPosition = localEnd == last && lastPosition.offset >= record.start
				&& lastPosition.offset <= record.end;
			for (rect in record.layout.selectionRangeRects(new TextPosition((useFirstPosition
				? firstPosition.offset : localStart) - record.start,
				useFirstPosition ? firstAffinity : 0),
				new TextPosition((useLastPosition ? lastPosition.offset : localEnd) - record.start,
				useLastPosition ? lastAffinity : 0)))
				result.push(new TextRangeRect(rect.start + record.start, rect.end + record.start,
					rect.x, rect.y + record.y, rect.width, rect.height, rect.visualLeftIsStart));
		}
		rangeGeometryCache.push(new TextEditorRangeGeometryCache(firstPosition.offset, lastPosition.offset,
			firstAffinity,
			lastAffinity, minY, maxY, result.copy()));
		if (rangeGeometryCache.length > 2)
			rangeGeometryCache.shift();
		return result;
	}

	/** The offset of the grapheme after the one at `offset`. */
	public function nextGrapheme(offset:Int):Int {
		ensureLive();
		var recordIndex = paragraphIndexAtOffset(offset);
		var record = paragraphs[recordIndex];
		var local = clamp(offset - record.start, 0, record.end - record.start);
		var next = record.layout.nextGrapheme(local);
		if (next == local && local >= record.end - record.start && recordIndex + 1 < paragraphs.length)
			return paragraphs[recordIndex + 1].start;
		return clamp(record.start + next, record.start, record.end);
	}

	/** The offset of the grapheme before the one at `offset`. */
	public function previousGrapheme(offset:Int):Int {
		ensureLive();
		var recordIndex = paragraphIndexAtOffset(offset);
		var record = paragraphs[recordIndex];
		var local = clamp(offset - record.start, 0, record.end - record.start);
		var previous = record.layout.previousGrapheme(local);
		if (previous == local && local == 0 && recordIndex > 0)
			return paragraphs[recordIndex - 1].end;
		return clamp(record.start + previous, record.start, record.end);
	}

	/** `offset` moved back to the start of the grapheme it is in. */
	public function alignGrapheme(offset:Int):Int {
		ensureLive();
		var record = paragraphAtOffset(offset);
		var local = clamp(offset - record.start, 0, record.end - record.start);
		return clamp(record.start + record.layout.alignGrapheme(local), record.start, record.end);
	}

	/** The start and end offsets of the word at `position`. */
	public function wordRange(position:TextPosition):Array<Int> {
		ensureLive();
		var record = paragraphAtOffset(position.offset);
		var local = clamp(position.offset - record.start, 0, record.end - record.start);
		record.layout.setCodeWordBoundaries(codeWordBoundaries);
		var range = record.layout.wordRange(new TextPosition(local, position.affinity));
		return [record.start + range[0], record.start + range[1]];
	}

	/** The word at the codepoint `offset`. */
	public function wordRangeAt(offset:Int):TextRange {
		ensureLive();
		var record = paragraphAtOffset(offset);
		var local = clamp(offset - record.start, 0, record.end - record.start);
		record.layout.setCodeWordBoundaries(codeWordBoundaries);
		var range = record.layout.wordRangeAt(local);
		return new TextRange(record.start + range.start, record.start + range.end);
	}

	/** The visual line at the codepoint `offset`, as wrapped. */
	public function lineRangeAt(offset:Int):TextRange {
		ensureLive();
		var record = paragraphAtOffset(offset);
		var local = clamp(offset - record.start, 0, record.end - record.start);
		var range = record.layout.lineRangeAt(local);
		var end = record.start + range.end;
		if (end == record.end && end < offsets.codepointCount)
			end++;
		return new TextRange(record.start + range.start, end);
	}

	/**
	 * The offset a word step from `offset` reaches, backward for a `direction` of -1 and forward for 1; `macStyle`
	 * follows macOS's word rules.
	 */
	public function moveWord(offset:Int, direction:Int, macStyle:Bool = false):Int {
		ensureLive();
		if (direction != -1 && direction != 1)
			throw "Text word movement arguments are invalid";
		var recordIndex = paragraphIndexAtOffset(offset);
		var record = paragraphs[recordIndex];
		var local = clamp(offset - record.start, 0, record.end - record.start);
		record.layout.setCodeWordBoundaries(codeWordBoundaries);
		var moved = record.layout.moveWord(local, direction, macStyle);
		if (moved == local && local >= record.end - record.start && direction > 0
			&& recordIndex + 1 < paragraphs.length)
			return paragraphs[recordIndex + 1].start;
		if (moved == local && local == 0 && direction < 0 && recordIndex > 0)
			return paragraphs[recordIndex - 1].end;
		return clamp(record.start + moved, record.start, record.end);
	}

	/**
	 * The offset a paragraph step from `offset` reaches, crossing to the neighbouring paragraph at its edge;
	 * `direction` is -1 or 1, and anything else throws.
	 */
	public function moveParagraph(offset:Int, direction:Int, macStyle:Bool = false):Int {
		ensureLive();
		if (direction != -1 && direction != 1)
			throw "Text paragraph movement arguments are invalid";
		var recordIndex = paragraphIndexAtOffset(offset);
		var record = paragraphs[recordIndex];
		var local = clamp(offset - record.start, 0, record.end - record.start);
		var moved = record.layout.moveParagraph(local, direction, macStyle);
		if (moved != local)
			return clamp(record.start + moved, record.start, record.end);
		if (direction < 0 && local == 0 && recordIndex > 0) {
			var previousParagraph = offsets.paragraphIndexAtOffset(record.start) - 1;
			return offsets.paragraphRangeAtIndex(previousParagraph).start;
		}
		if (direction > 0 && local == record.end - record.start && recordIndex + 1 < paragraphs.length)
			return paragraphs[recordIndex + 1].start;
		return clamp(record.start + moved, record.start, record.end);
	}

	/** Whether the layout has been disposed of. */
	public function isDisposed():Bool return disposed;

	public function dispose():Void {
		if (disposed)
			return;
		for (record in paragraphs)
			record.dispose();
		clearRangeGeometryCache();
		scratchColorBuffer.truncate(0);
		paragraphs = [];
		disposed = true;
	}

	function recomputeMetrics(rowsChanged:Bool = true):Void {
		geometryRevision++;
		if (rowsChanged) visualRowsRevision++;
		contentWidth = 0.0;
		contentHeight = 0.0;
		firstBaseline = 0.0;
		hasBaseline = false;
		placing = true;
		var estimate = paragraphStyle.wrap == haxeon.ui.TextStyle.TextWrap.None;
		// The first group is always shaped: it gives the baseline and the row height the others are estimated with.
		estimatedRowHeight = 0.0;
		if (paragraphs.length > 0) {
			var first = paragraphs[0];
			measureRecord(first);
			if (estimate && paragraphs.length > 1) {
				var rows = first.rows;
				var rowCount = rows != null ? (rows.length - 1).max(1) : first.paragraphCount.max(1);
				estimatedRowHeight = (first.height / rowCount).max(1.0);
			}
		}
		for (index in 0...paragraphs.length) {
			var record = paragraphs[index];
			record.y = contentHeight;
			if (index > 0) {
				if (record.laidOut || !estimate) measureRecord(record);
				else record.height = estimatedHeight(record);
			}
			if (!hasBaseline && record.laidOut) {
				if (!record.hasFirstCaretY) {
					record.firstCaretY = record.layout.caretAt(0, 0).y;
					record.hasFirstCaretY = true;
				}
				firstBaseline = record.y + record.firstCaretY;
				hasBaseline = firstBaseline.isFinite() && firstBaseline >= 0.0;
			}
			contentHeight += record.height;
		}
		placing = false;
	}

	function estimatedHeight(record:TextEditorParagraphRecord):Float
		return (record.paragraphCount * estimatedRowHeight).max(1.0);

	/** Sets a shaped group's height from its layout, and widens the content to it. */
	function measureRecord(record:TextEditorParagraphRecord):Void {
		if (record.laidOut && record.metricsValid) {
			record.height = record.measuredHeight;
			contentWidth = contentWidth.max(record.measuredWidth);
			return;
		}
		var metrics = record.layout.measure();
		var lineHeight = paragraphStyle.lineHeight == null ? 0.0 : paragraphStyle.lineHeight;
		if (lineHeight <= 0.0) {
			var caret = record.layout.caretAt(0, 0);
			record.firstCaretY = caret.y;
			record.hasFirstCaretY = true;
			lineHeight = (caret.descender - caret.ascender).abs();
		}
		record.measuredWidth = metrics.width;
		record.measuredHeight = metrics.height.max(lineHeight.max(1.0));
		record.metricsValid = true;
		record.height = record.measuredHeight;
		contentWidth = contentWidth.max(record.measuredWidth);
	}

	/** Shapes a group when its geometry is first needed. */
	internal function shape(record:TextEditorParagraphRecord):TextLayout
		return TextLayout.create(fonts, record.text, width, textStyle, paragraphStyle);

	/** After a group is shaped outside recomputeMetrics: its real height replaces the estimate, moving the groups after it. */
	internal function shaped(record:TextEditorParagraphRecord):Void {
		if (placing) return;
		var previousHeight = record.height, previousWidth = contentWidth;
		measureRecord(record);
		var delta = record.height - previousHeight;
		if (delta == 0.0) {
			if (contentWidth != previousWidth) geometryRevision++;
			return;
		}
		var index = paragraphIndexAtOffsetIn(paragraphs, record.start, offsets.codepointCount);
		while (index < paragraphs.length && paragraphs[index] != record) index++;
		for (next in index + 1...paragraphs.length) paragraphs[next].y += delta;
		contentHeight += delta;
		if (record.y + previousHeight <= scrollAnchorY) scrollShift += delta;
		geometryRevision++;
		visualRowsRevision++;
		clearRangeGeometryCache();
	}

	/** Paragraph groups shaped so far, and all of them: an unwrapped document shapes only what was needed. */
	public function shapedGroups():{shaped:Int, total:Int} {
		var shaped = 0;
		for (record in paragraphs) if (record.laidOut) shaped++;
		return {shaped: shaped, total: paragraphs.length};
	}

	/** How far content above `scrollAnchorY` moved since the last call, as groups there were shaped. */
	public function takeScrollShift():Float {
		var shift = scrollShift;
		scrollShift = 0.0;
		return shift;
	}

	function paragraphAtY(y:Float):TextEditorParagraphRecord {
		if (y <= 0.0)
			return paragraphs[0];
		for (record in paragraphs)
			if (y < record.y + record.height)
				return record;
		return paragraphs[paragraphs.length - 1];
	}

	function paragraphAtOffset(offset:Int):TextEditorParagraphRecord
		return paragraphs[paragraphIndexAtOffset(offset)];

	function paragraphIndexAtOffset(offset:Int):Int {
		return paragraphIndexAtOffsetIn(paragraphs, offset, offsets.codepointCount);
	}

	static function paragraphIndexAtOffsetIn(records:Array<TextEditorParagraphRecord>,
			offset:Int, documentLength:Int):Int {
		var value = clamp(offset, 0, documentLength);
		var low = 0;
		var high = records.length - 1;
		while (low <= high) {
			var middle = (low + high) >> 1;
			var record = records[middle];
			if (value < record.start)
				high = middle - 1;
			else if (value > record.end)
				low = middle + 1;
			else
				return middle;
		}
		return clamp(low, 0, records.length - 1);
	}

	function ensureLive():Void {
		if (disposed)
			throw "Editor layout has been disposed";
	}

	function clearRangeGeometryCache():Void
		rangeGeometryCache = [];

	static function containsRecord(records:Array<TextEditorParagraphRecord>,
			value:TextEditorParagraphRecord):Bool {
		for (record in records)
			if (record == value)
				return true;
		return false;
	}

	static inline function clamp(value:Int, low:Int, high:Int):Int
		return value < low ? low : (value > high ? high : value);
}

internal class TextEditorParagraphRecord implements Disposable {
	public var start:Int;
	public var end:Int;
	public var text:String;
	public var y:Float;
	public var height:Float;
	public var measuredWidth:Float = 0.0;
	public var measuredHeight:Float = 0.0;
	public var metricsValid:Bool = false;
	public var reused:Bool = false;
	public var firstCaretY:Float = 0.0;
	public var hasFirstCaretY:Bool = false;
	public var renderColor:Null<Color>;
	public var renderRanges:Null<Array<TextColorRange>>;
	/** Cached packed `(localStart, localEnd, rgba32)` triplets last uploaded to `layout`, reused in place. */
	public var renderPackedRanges:Null<Array<Int>>;
	/** Whether `renderPackedRanges` reflects the native layout's current foreground ranges. */
	public var hasRenderPackedRanges:Bool = false;
	/** Visual rows of this paragraph's current layout (see TextEditorLayout.measureRows); null until measured. */
	public var rows:Null<Array<TextEditorParagraphRow>>;
	/** Paragraphs in the group, which estimate its height until it is shaped. */
	public var paragraphCount:Int = 1;
	/** The row height estimated rows were made with. */
	public var rowsHeight:Float = 0.0;
	/** The group's shaped layout, made when first needed. */
	public var layout(get, never):TextLayout;
	public var laidOut(get, never):Bool;
	var value:Null<TextLayout> = null;
	/** The layout the group belongs to, which shapes it (`TextEditorLayout.shape`) and places it once shaped. */
	final owner:TextEditorLayout;
	var whitespaceText:Null<String>;
	var whitespace:Array<{start:Int, end:Int, kind:Int}> = [];
	var directionText:Null<String>;
	var rightToLeft = false;

	/** Whether the text holds a right-to-left character or mark, which can make a paragraph's base direction
		right-to-left. A superset of the strong right-to-left ranges, so it never misses one. */
	public function hasRightToLeftText():Bool {
		if (directionText == text) return rightToLeft;
		directionText = text;
		rightToLeft = false;
		for (code in text.codePoints()) {
			// Hebrew to NKo and Arabic extensions, presentation forms, the RLM/RLE/RLO/RLI marks, and the supplementary
			// right-to-left blocks.
			if ((code >= 0x0590 && code <= 0x08ff) || (code >= 0xfb1d && code <= 0xfdff)
				|| (code >= 0xfe70 && code <= 0xfeff) || code == 0x200f || code == 0x202b || code == 0x202e
				|| code == 0x2067 || (code >= 0x10800 && code <= 0x10fff) || (code >= 0x1e800 && code <= 0x1efff)) {
				rightToLeft = true;
				break;
			}
		}
		return rightToLeft;
	}

	public function whitespaceTokens():Array<{start:Int, end:Int, kind:Int}> {
		if (whitespaceText == text) return whitespace;
		whitespaceText = text;
		whitespace = [];
		// A carriage return and the line feed after it are one line break.
		var point = 0, afterReturn = false;
		for (code in text.codePoints()) {
			if (code == 10 && afterReturn) {
				whitespace[whitespace.length - 1].end = point + 1;
				afterReturn = false;
				point++;
				continue;
			}
			var kind = code == 32 ? 0 : code == 9
				? 1 : (code == 10 || code == 13 || code == 0x85 || code == 0x2028 || code == 0x2029) ? 2 : -1;
			if (kind >= 0) whitespace.push({start: point, end: point + 1, kind: kind});
			afterReturn = code == 13;
			point++;
		}
		return whitespace;
	}


	function get_laidOut():Bool
		return value != null;

	function get_layout():TextLayout {
		var current = value;
		if (current == null) {
			current = owner.shape(this);
			value = current;
			// Rows estimated before it was shaped give way to measured ones.
			rows = null;
			metricsValid = false;
			hasFirstCaretY = false;
			owner.shaped(this);
		}
		return current;
	}

	public var endsWithCr:Bool;

	/** Replaces the text, reshaping now only if the group is already shaped. */
	public function setText(next:String, width:Float, textStyle:TextStyle, paragraphStyle:ParagraphStyle):Void {
		text = next;
		endsWithCr = StringTools.endsWith(next, "\r");
		metricsValid = false;
		hasFirstCaretY = false;
		if (value != null) value.update(next, width, textStyle, paragraphStyle);
	}

	/** Replaces `start...end` of the text with `replacement`, reshaping only that if the group is shaped. */
	public function editText(start:Int, end:Int, replacement:String, next:String):Void {
		text = next;
		endsWithCr = StringTools.endsWith(next, "\r");
		metricsValid = false;
		hasFirstCaretY = false;
		if (value != null) value.edit(start, end, replacement, next);
	}

	public function dispose():Void {
		if (value != null) value.dispose();
		value = null;
		hasRenderPackedRanges = false;
		metricsValid = false;
		hasFirstCaretY = false;
	}

	public function new(text:String, owner:TextEditorLayout) {
		this.text = text;
		this.owner = owner;
		endsWithCr = StringTools.endsWith(text, "\r");
		start = 0;
		end = 0;
		y = 0.0;
		height = 0.0;
		renderColor = null;
		renderRanges = null;
		renderPackedRanges = null;
		hasRenderPackedRanges = false;
		rows = null;
	}
}

/** Cached selection geometry for one active editor range and viewport. */
internal class TextEditorRangeGeometryCache {
	public final start:Int;
	public final end:Int;
	public final startAffinity:Int;
	public final endAffinity:Int;
	public final minY:Float;
	public final maxY:Float;
	public final rectangles:Array<TextRangeRect>;

	public function new(start:Int, end:Int, startAffinity:Int, endAffinity:Int,
			minY:Float, maxY:Float, rectangles:Array<TextRangeRect>) {
		this.start = start;
		this.end = end;
		this.startAffinity = startAffinity;
		this.endAffinity = endAffinity;
		this.minY = minY;
		this.maxY = maxY;
		this.rectangles = rectangles;
	}
}

/** One visual row of a paragraph, in offsets and vertical bounds relative to the paragraph. */
internal class TextEditorParagraphRow {
	public final start:Int;
	public final end:Int;
	public final top:Float;
	public final bottom:Float;

	public function new(start:Int, end:Int, top:Float, bottom:Float) {
		this.start = start;
		this.end = end;
		this.top = top;
		this.bottom = bottom;
	}
}

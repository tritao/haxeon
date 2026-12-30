package haxeon.ui.widgets.text;

import haxeon.editor.ChangeDesc;
import haxeon.editor.TextDocument.TextDocumentBuffer;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutContent;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextCaret;
import haxeon.ui.TextLayout.TextMetrics;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextLayout.TextRange;
import haxeon.ui.TextLayout.TextRangeRect;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.text.SegmentMap.HeightOracle;
import haxeon.ui.widgets.text.SegmentMap.LayoutSegment;
import haxeon.ui.widgets.text.SegmentMap.SegmentSummary;
import haxeon.ui.widgets.text.SegmentMap.SegmentVisualRow;
import haxeon.ui.widgets.text.TextDecoration.TextFoldRange;
import haxeon.ui.widgets.text.TextDecoration.TextInlineHint;
import haxeon.ui.widgets.text.TextEditorState;

/**
 * Retained, virtualized layout for one editor document.
 *
 * Backed by a `SegmentMap` (`SumTree<LayoutSegment, SegmentSummary>`) and `LineCutter`:
 * - Large documents (both unwrapped and wrapped) open in O(1) time and memory by
 *   collapsing unshaped runs into `Gap` leaves and shaping only line 0 for metrics.
 * - Pathological long lines (minified JS/JSON, huge single lines) are cut by
 *   `LineCutter` into bounded pieces that share the line's base bidi direction.
 * - Realized native `TextLayout`s are deterministically evicted and disposed once
 *   they exceed `maxRealizedLayouts`, while retaining measured `(rows, height, width)`
 *   and visual rows in the `SegmentMap` so scrollbar height never jumps.
 * - Height corrections above `scrollAnchorY` (or the viewport anchor) are reported
 *   through `takeScrollShift()` and `onScrollAdjust` so scrolling stays rock-solid.
 */
class TextEditorLayout implements Disposable {
	/** Documents up to this many code points and `exactLines` lines stay fully realized. */
	public static var exactLimit:Int = 65536;

	/** Maximum logical line count eligible for eager full realization. */
	public static var exactLines:Int = 512;

	/** Overscan distance realized around the viewport, biased by scroll direction. */
	static inline final viewportMargin:Float = 1000.0;

	/** Minimum margin inside the previously covered window before re-running viewport realization. */
	static inline final hysteresis:Float = 100.0;

	/** Maximum consecutive segments grouped per provider call during painting. */
	static inline final segmentsPerGroup:Int = 64;

	/** Maximum lines expanded out of a gap in one step of viewport realization. */
	static inline final gapExpansion:Int = 256;

	/** Anchor sample offset below the viewport top. */
	static inline final anchorOffsetY:Float = 8.0;

	/** Fallback viewport height when callers have not supplied one yet. */
	static inline final defaultViewport:Float = 1000.0;

	/** Shared global cap on live native text layouts across all editor instances. */
	internal static inline final globalLayoutBudget:Int = 2800;

	internal static var liveLayouts:Int = 0;
	static final instances:Array<TextEditorLayout> = [];

	/** Deterministic per-editor cap on live realized `TextLayout`s in virtualized mode. */
	public var maxRealizedLayouts:Int = 384;

	/** Total number of `TextLayout`s evicted and disposed by bounded cache enforcement. */
	public private(set) var evictedCount:Int = 0;

	/** Explicit code editing policy, independent of wrapping and syntax highlighting. */
	public var codeWordBoundaries:Bool = false;

	/** The whole text. */
	public var text:String {
		get return offsets.text;
	}

	/** The width it wraps at, in logical pixels. */
	public private(set) var width:Float;

	/** Changes whenever edits or shaping constraints recompute paragraph geometry. */
	public private(set) var geometryRevision:Int = 0;

	/** Logical/visual row boundaries and vertical placement; unwrapped viewport widths do not change these. */
	public private(set) var visualRowsRevision:Int = 0;

	/** The font, size and spacing it is shaped with. */
	public var textStyle:TextStyle;

	/** The wrapping, alignment and line height it is laid out with. */
	public var paragraphStyle:ParagraphStyle;

	/** How many logical paragraphs (lines) the document has. */
	public var paragraphCount:Int {
		get return offsets.paragraphCount();
	}

	/** Number of segments currently holding a live native `TextLayout`. */
	public var realizedCount:Int {
		get return map.summary().realized;
	}

	/** Number of segments whose geometry has been measured from a shaped layout (including evicted ones). */
	public var measuredCount:Int {
		get return map.summary().measured;
	}

	/**
	 * Supplies sorted, disjoint absolute codepoint ranges for one visible run of lines.
	 * Ranges may extend beyond the requested run and are clipped to each segment.
	 */
	public var paintRunProvider:Null<(Int, Int) -> Array<TextPaintRun>>;

	/**
	 * Zero-allocation alternative to `paintRunProvider`: writes sorted, disjoint `(start, end, rgba32)`
	 * triplets (absolute codepoint offsets and packed RGBA via `Color.toRgbaInt`) into the provided
	 * scratch buffer. When set, takes precedence over `paintRunProvider`.
	 */
	public var colorRunBufferProvider:Null<(Int, Int, Array<Int>) -> Void>;

	/** Supplies decorations of a range of the text, queried at paint time. */
	public var decorationProvider:Null<(Int, Int) -> Array<TextDecoration>>;

	/** Supplies inline ghost annotations (e.g. LSP inlay hints) painted at the end of visible lines. */
	public var inlineHintProvider:Null<(Int, Int) -> Array<TextInlineHint>>;

	/** Where a view's content starts (its scroll offset); height changes above it accumulate into `takeScrollShift`. */
	public var scrollAnchorY:Float = 0.0;

	/** Optional immediate callback invoked when viewport anchoring compensates for height changes above the viewport. */
	public var onScrollAdjust:Null<(Float) -> Void>;

	internal final map:SegmentMap;
	internal final oracle:HeightOracle;
	final realized:Array<LayoutSegment>;
	final scratchColorBuffer:Array<Int> = [];
	final segmentColorBuffer:Array<Int> = [];
	final inlays:TextEditorInlays = TextEditorInlays();
	final folding:TextEditorFolding = TextEditorFolding();
	var rangeGeometryCache:Array<TextEditorRangeGeometryCache>;
	internal var offsets:TextDocumentBuffer;
	var layoutRevision:Int = -1;
	var exact:Bool = true;
	var probed:Bool = false;
	var minimumRowHeight:Float = 1.0;
	var firstBaseline:Float = 0.0;
	var hasBaseline:Bool = false;
	var frame:Int = 0;
	var viewportTop:Float = 0.0;
	var viewportHeight:Float = 0.0;
	var scrollDirection:Int = 0;
	internal var coveredTop:Float = 1.0;
	internal var coveredBottom:Float = 0.0;
	var anchorOffset:Int = -1;
	var anchorTop:Float = 0.0;
	var heightsChanged:Bool = false;
	var scrollShift:Float = 0.0;
	var disposed:Bool = false;

	/**
	 * Creates a layout of `value` at `width`; `offsetMap` shares a document's buffer instead of copying.
	 * Throws when `fonts` is disposed or arguments are invalid.
	 */
	public function new(internal final fonts:FontCollection, value:String, width:Float, textStyle:TextStyle,
			paragraphStyle:ParagraphStyle, ?offsetMap:TextDocumentBuffer) {
		if (fonts == null || fonts.isDisposed())
			throw Exception("Editor layout requires a live font collection");
		if (width <= 0.0 || textStyle == null || paragraphStyle == null)
			throw Exception("Editor layout arguments are invalid");
		this.width = 0.0;
		this.textStyle = textStyle;
		this.paragraphStyle = paragraphStyle;
		paintRunProvider = null;
		colorRunBufferProvider = null;
		decorationProvider = null;
		inlineHintProvider = null;
		onScrollAdjust = null;
		map = SegmentMap();
		oracle = HeightOracle();
		realized = [];
		rangeGeometryCache = [];
		offsets = TextDocumentBuffer("");
		instances.push(this);
		if (offsetMap == null)
			update(value, width, this.textStyle, this.paragraphStyle);
		else
			updateDocument(offsetMap, width, this.textStyle, this.paragraphStyle);
	}

	/** Document code-point offsets where each non-gap segment or cut-line piece starts. */
	public function segmentStarts():Array<Int> {
		ensureLive();
		var result:Array<Int> = [];
		var start = 0;
		for (item in map.slice(0, map.length)) {
			if (!item.gap)
				result.push(start);
			start += item.characters + item.breaks;
		}
		return result;
	}

	/** Reports the first inconsistency between the segment map and the document, or null when valid. */
	public function validate():Null<String> {
		ensureLive();
		var treeProblem = map.validate();
		if (treeProblem != null)
			return "segment tree: " + treeProblem;
		var summary = map.summary();
		if (summary.lines != offsets.paragraphCount())
			return "line count " + summary.lines + " differs from " + offsets.paragraphCount();
		if (summary.span != offsets.codepointCount + 1)
			return "span " + summary.span + " differs from " + (offsets.codepointCount + 1);
		if (summary.realized != realized.length)
			return "realized count " + summary.realized + " differs from " + realized.length;
		for (segment in realized) {
			if (segment.layout == null)
				return "realized segment without a layout";
		}
		var items = map.slice(0, map.length);
		var start = 0;
		for (index in 0...items.length) {
			var item = items[index];
			if (!item.gap) {
				if (item.characters > LineCutter.threshold)
					return "piece " + index + " is longer than the cut threshold";
				var itemLayout = item.layout;
				if (itemLayout != null
					&& rawSegmentText(item, itemLayout) != offsets.sliceCodepoints(start, start + item.characters)) {
					return "piece " + index + " holds stale text";
				}
			}
			start += item.characters + item.breaks;
			var continued = index > 0 && !items[index - 1].gap && items[index - 1].breaks == 0;
			if (item.gap ? continued : (item.lines == 0) != continued)
				return "piece chain broken at item " + index;
		}
		if (items.length > 0 && !items[items.length - 1].gap && items[items.length - 1].breaks == 0)
			return "the last line is not closed";
		return null;
	}

	/** Updates only the lines whose text or shaping inputs changed. */
	public function update(value:String, nextWidth:Float, nextTextStyle:TextStyle,
			nextParagraphStyle:ParagraphStyle, ?offsetMap:TextDocumentBuffer):Void {
		ensureLive();
		if (nextWidth <= 0.0 || nextTextStyle == null || nextParagraphStyle == null)
			throw Exception("Editor layout update arguments are invalid");
		var actualText = value ?? "";
		var nextOffsets = offsetMap ?? TextDocumentBuffer(actualText);
		if (nextOffsets.text != actualText)
			nextOffsets = TextDocumentBuffer(actualText);
		updateDocument(nextOffsets, nextWidth, nextTextStyle, nextParagraphStyle);
	}

	/** Brings the layout up to date with a document buffer, applying recorded changes incrementally when possible. */
	public function updateDocument(nextOffsets:TextDocumentBuffer, nextWidth:Float,
			nextTextStyle:TextStyle, nextParagraphStyle:ParagraphStyle):Void {
		ensureLive();
		if (nextOffsets == null || nextWidth <= 0.0 || nextTextStyle == null || nextParagraphStyle == null)
			throw Exception("Editor layout update arguments are invalid");
		var styleChanged = stylesDiffer(textStyle, nextTextStyle, paragraphStyle, nextParagraphStyle);
		var sameDocument = nextOffsets == offsets && layoutRevision >= 0;
		var widthChanged = nextWidth != width;

		if (sameDocument && !styleChanged && !widthChanged && nextOffsets.revision == layoutRevision)
			return;

		textStyle = nextTextStyle;
		paragraphStyle = nextParagraphStyle;

		// Width-only resize with the same document revision and style.
		if (sameDocument && !styleChanged && nextOffsets.revision == layoutRevision && widthChanged) {
			if (paragraphStyle.wrap == TextWrap.None) {
				resizeUnwrapped(nextWidth);
				return;
			}
			// Wrapped width change: rows change.
			var mappedAnchor = anchorOffset;
			var keepLayouts = exact;
			rebuild(nextOffsets, nextWidth, mappedAnchor, keepLayouts, true);
			return;
		}

		var change:Null<ChangeDesc> = null;
		if (sameDocument && nextOffsets.revision != layoutRevision)
			change = nextOffsets.changeSince(layoutRevision);
		if (change != null && !styleChanged && !widthChanged && applyChange(nextOffsets, change))
			return;

		var mappedAnchor = -1;
		if (anchorOffset >= 0 && sameDocument) {
			if (nextOffsets.revision == layoutRevision)
				mappedAnchor = anchorOffset;
			else if (change != null) {
				var mapped = change.mapPosition(anchorOffset, -1);
				mappedAnchor = mapped ?? -1;
			}
		}
		if (styleChanged)
			probed = false;
		var keepLayouts = sameDocument && nextOffsets.revision == layoutRevision && exact && !styleChanged;
		rebuild(nextOffsets, nextWidth, mappedAnchor, keepLayouts, true);
	}

	/** Replaces the text; `offsetMap` shares a document's buffer. */
	public function setText(value:String, ?offsetMap:TextDocumentBuffer):Void
		update(value, width, textStyle, paragraphStyle, offsetMap);

	/** Applies one replacement in old document offsets to only the segments it touches. */
	public function setTextAfterEdit(nextOffsets:TextDocumentBuffer, oldStart:Int, oldEnd:Int,
			newStart:Int, newEnd:Int, oldDocumentLength:Int):Void {
		ensureLive();
		if (nextOffsets == null)
			throw Exception("Editor layout update requires a document");
		if (nextOffsets != offsets || layoutRevision < 0 || nextOffsets.revision != layoutRevision + 1
			|| oldDocumentLength != map.summary().span - 1 || newStart != oldStart || oldEnd < oldStart
			|| oldEnd > oldDocumentLength || newEnd < newStart || newEnd > nextOffsets.codepointCount) {
			updateDocument(nextOffsets, width, textStyle, paragraphStyle);
			return;
		}
		replaceRange(nextOffsets, oldStart, oldEnd, newEnd, oldDocumentLength);
	}

	/**
	 * Moves the realized viewport window and evicts stale off-screen layouts.
	 * Height adjustments above the anchor line are reported through `onScrollAdjust`
	 * or `takeScrollShift`.
	 */
	public function setViewport(top:Float, height:Float):Void {
		ensureLive();
		if (!top.isFinite() || !height.isFinite() || height < 0.0)
			throw Exception("Editor layout viewport is invalid");
		var next = top < 0.0 ? 0.0 : top;
		scrollDirection = next > viewportTop + 0.5 ? 1 : (next < viewportTop - 0.5 ? -1 : scrollDirection);
		viewportTop = next;
		viewportHeight = height;
		scrollAnchorY = next;
		captureAnchor();
		if (exact)
			return;
		var bottom = viewportTop + (viewportHeight > 0.0 ? viewportHeight : defaultViewport);
		if (coveredTop <= viewportTop - hysteresis && coveredBottom >= bottom + hysteresis) {
			evictUnused();
			return;
		}
		realizeViewport();
	}

	/** The total size of the laid-out document (measured + estimated). */
	public function measure():TextMetrics {
		ensureLive();
		var summary = map.summary();
		return TextMetrics(0.0, 0.0, summary.width, summary.height);
	}

	/** First visual caret of a logical paragraph. */
	public function paragraphCaret(index:Int):TextCaret {
		ensureLive();
		if (index < 0 || index >= paragraphCount)
			throw Exception("Paragraph index out of bounds");
		return caretAt(offsets.paragraphRangeAtIndex(index).start, 0);
	}

	/**
	 * Resolved visual rows, including wrapped continuations and the final empty row.
	 * Offsets are absolute code points and contiguous; vertical bounds are in document coordinates.
	 * Unrealized gaps contribute estimated single/multi-row entries without forcing shaping.
	 */
	public function visualRows():Array<{start:Int, end:Int, top:Float, bottom:Float}> {
		ensureLive();
		var rows:Array<{start:Int, end:Int, top:Float, bottom:Float}> = [];
		var totalLines = offsets.paragraphCount();
		var items = map.slice(0, map.length);
		var start = 0;
		var top = 0.0;
		var line = 0;
		for (item in items) {
			if (item.hidden) {
				start += item.characters + item.breaks;
				line += item.lines;
				continue;
			}
			if (item.gap) {
				var perLine = item.height / item.lines;
				for (offsetIndex in 0...item.lines) {
					var range = offsets.paragraphRangeAtIndex(line + offsetIndex);
					var rowTop = top + offsetIndex * perLine;
					var rowBottom = top + (offsetIndex + 1) * perLine;
					var rowEnd = line + offsetIndex + 1 < totalLines ? range.end + 1 : range.end;
					rows.push({
						start: range.start,
						end: rowEnd,
						top: rowTop,
						bottom: rowBottom
					});
				}
			} else {
				var local = segmentVisualRows(item);
				for (row in local) {
					rows.push({
						start: start + row.start,
						end: start + row.end,
						top: top + row.top,
						bottom: top + row.bottom
					});
				}
			}
			top += item.height;
			start += item.characters + item.breaks;
			line += item.lines;
		}
		if (rows.length == 0) {
			rows.push({
				start: 0,
				end: 0,
				top: 0.0,
				bottom: oracle.rowHeight.max(1.0)
			});
		} else {
			for (index in 0...rows.length - 1)
				rows[index].end = rows[index + 1].start;
			rows[rows.length - 1].end = offsets.codepointCount;
		}
		return rows;
	}

	/** Logical paragraph containing a vertical position in the document. */
	public function paragraphIndexAtY(y:Float):Int {
		ensureLive();
		return offsets.paragraphIndexAtOffset(hitTest(0.0, y).offset);
	}

	/** Measures this retained content against the constraints of a Custom node. */
	public function measureForConstraints(constraints:LayoutMeasureConstraints):LayoutMeasureResult {
		ensureLive();
		if (constraints == null || constraints.maxWidth < constraints.minWidth
			|| constraints.maxHeight < constraints.minHeight) {
			throw Exception("Editor layout constraints are invalid");
		}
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
		if (!measuredHasBaseline && map.length > 0) {
			var firstSeg = segmentAtOffset(0);
			var firstCaret = firstSeg.layout.caretAt(0, 0);
			baseline = firstCaret.y;
			measuredHasBaseline = baseline.isFinite() && baseline >= 0.0 && baseline <= measuredHeight;
		}
		return LayoutMeasureResult(measuredWidth, measuredHeight, baseline, measuredHasBaseline);
	}

	/** Whitespace is a paint-only decoration; source offsets and shaping stay unchanged. */
	public function paintWhitespace(canvas:Canvas, mode:String, selections:Array<TextSelection>,
			color:Color, selectedColor:Color, minY:Float, maxY:Float, minX:Float, maxX:Float):Void {
		ensureLive();
		TextEditorWhitespace.paint(this, canvas, mode, selections, color, selectedColor,
			minY, maxY, minX, maxX);
	}

	/** Paints retained segments intersecting the visible document range. */
	public function paint(canvas:Canvas, color:Color, minY:Float = 0.0, maxY:Float = 1.0e30,
			minX:Float = 0.0, maxX:Float = 1.0e30, includeBackground:Bool = true):Void {
		ensureLive();
		if (canvas == null)
			throw Exception("Editor layout paint arguments are invalid");
		frame++;
		var visibleList = visibleSegments(minY, maxY);
		if (inlays.syncForVisible(this, visibleList))
			visibleList = visibleSegments(minY, maxY);
		if (includeBackground)
			paintDecorations(canvas, true, minY, maxY, minX, maxX);
		var bufferProvider = colorRunBufferProvider;
		var runProvider = paintRunProvider;
		for (group in groups(visibleList)) {
			if (bufferProvider != null) {
				applyPackedGroupRanges(group, bufferProvider, color, canvas);
			} else if (runProvider != null) {
				var ranges = foregroundRanges(group, runProvider);
				var rangeIndex = 0;
				for (visible in group) {
					var segment = visible.segment;
					if (segment.characters == 0 && segment.inlayProjection == null)
						continue;
					updateSegmentColor(visible, color);
					while (rangeIndex < ranges.length && ranges[rangeIndex].end <= visible.start)
						rangeIndex++;
					applyForegroundRanges(visible, ranges, rangeIndex);
					canvas.drawText(visible.layout, 0.0, visible.top);
				}
			} else {
				for (visible in group) {
					var segment = visible.segment;
					if (segment.characters == 0 && segment.inlayProjection == null)
						continue;
					updateSegmentColor(visible, color);
					clearForegroundRanges(visible);
					canvas.drawText(visible.layout, 0.0, visible.top);
				}
			}
		}
		paintDecorations(canvas, false, minY, maxY, minX, maxX);
		inlays.paintPills(this, canvas, visibleList, minX, maxX);
		folding.paintPills(this, canvas, color, visibleList, minX, maxX);
		evictUnused();
	}

	internal static inline function rawSegmentText(segment:LayoutSegment, segLayout:TextLayout):String {
		final proj = segment.inlayProjection;
		return proj != null ? proj.rawText : segLayout.text;
	}

	@:allow(haxeon.ui.widgets.text.TextEditorInlays)
	@:allow(haxeon.ui.widgets.text.TextEditorWhitespace)
	internal static inline function segmentCaretAt(segLayout:TextLayout, offset:Int, affinity:Int):TextCaret
		return segLayout.caretAt(offset, affinity);

	/** Synchronizes mid-line inlay projections for the active viewport immediately (e.g. when presentation changes). */
	public function syncInlineHints():Void {
		ensureLive();
		if (map.length == 0)
			return;
		final minY = viewportHeight > 0.0 ? viewportTop : 0.0;
		final maxY = viewportHeight > 0.0 ? viewportTop + viewportHeight : map.summary().height;
		inlays.syncForVisible(this, visibleSegments(minY, maxY));
	}

	/** Returns the mid-line inline hint pill at `(x, y)` in document layout coordinates, or null. */
	public function inlineHintAt(x:Float, y:Float):Null<TextInlineHint> {
		ensureLive();
		return inlays.inlineHintAt(this, x, y);
	}

	/** Replaces active collapsed code-folding ranges, normalizing overlapping or nested spans. */
	public function setFoldedRanges(ranges:Null<Array<TextFoldRange>>):Bool {
		ensureLive();
		return folding.setRanges(this, ranges);
	}

	/** Returns a copy of the active normalized collapsed code-folding ranges. */
	public function foldedRanges():Array<TextFoldRange> {
		ensureLive();
		return folding.activeRanges();
	}

	/** Removes the given collapsed fold range (or any overlapping fold). Returns whether anything changed. */
	public function unfoldRange(range:TextFoldRange):Bool {
		ensureLive();
		return folding.unfoldRange(this, range);
	}

	/** Returns whether logical line `line` is hidden inside a collapsed code-folding range. */
	public function isLineHidden(line:Int):Bool {
		ensureLive();
		return folding.isLineHidden(line);
	}

	/** Returns the collapsed fold range whose header is logical line `line`, or null. */
	public function foldStartingAt(line:Int):Null<TextFoldRange> {
		ensureLive();
		return folding.foldStartingAt(line);
	}

	/** Returns the collapsed fold range hiding logical line `line` (`startLine < line <= endLine`), or null. */
	public function foldContaining(line:Int):Null<TextFoldRange> {
		ensureLive();
		return folding.foldContaining(line);
	}

	/** Returns the collapsed fold range whose inline `…` pill intersects `(x, y)` in document coordinates, or null. */
	public function foldedPillAt(x:Float, y:Float):Null<TextFoldRange> {
		ensureLive();
		return folding.pillAt(this, x, y);
	}

	/** Returns the next visible logical line index in `direction` (`-1` or `1`), skipping hidden blocks. */
	public function nextVisibleLine(line:Int, direction:Int):Int {
		ensureLive();
		return folding.nextVisibleLine(line, direction, offsets.paragraphCount());
	}

	/** Paints one decoration layer using cached measured range geometry. */
	public function paintDecorations(canvas:Canvas, behindText:Bool, minY:Float, maxY:Float,
			minX:Float, maxX:Float):Void {
		ensureLive();
		var provider = decorationProvider;
		if (provider == null)
			return;
		for (group in groups(visibleSegments(minY, maxY))) {
			var groupStart = group[0].start;
			var lastItem = group[group.length - 1];
			var groupLimit = lastItem.end + lastItem.segment.breaks;
			if (groupLimit > offsets.codepointCount)
				groupLimit = offsets.codepointCount;
			var groupTop = group[0].top;
			var groupBottom = lastItem.bottom;
			var values = provider(groupStart, groupLimit);
			if (values == null)
				throw Exception("Text decoration provider returned null");
			for (value in values) {
				if (value == null || value.end > offsets.codepointCount)
					throw Exception("Text decoration is outside the document");
				var isBackground = value.kind == Background || value.kind == WholeLineBackground;
				if (isBackground != behindText)
					continue;
				if (value.start == value.end) {
					if (value.start < groupStart || value.start > groupLimit
						|| (value.start == groupLimit && groupLimit < offsets.codepointCount)) {
						continue;
					}
				} else if (value.end <= groupStart || value.start >= groupLimit) {
					continue;
				}
				var rects = value.rectangles(this, minY.max(groupTop), maxY.min(groupBottom));
				value.paint(canvas, rects, minX, maxX);
			}
		}
	}

	/**
	 * Fast-path underline rectangles for unwrapped left-to-right text: two caret queries per
	 * segment instead of per grapheme. Returns null when wrapping, right-to-left text, or an
	 * unshaped segment requires falling back to `selectionRangeRects`.
	 */
	@:allow(haxeon.ui.widgets.text.TextDecoration)
	internal function underlineRects(start:Int, end:Int, minY:Float, maxY:Float):Null<Array<Rect>> {
		ensureLive();
		if (paragraphStyle.wrap != TextWrap.None || paragraphStyle.direction == TextDirection.Rtl
			|| !minY.isFinite() || !maxY.isFinite() || maxY < minY) {
			return null;
		}
		var first = start.clamp(0, offsets.codepointCount);
		var last = end.clamp(0, offsets.codepointCount);
		var result:Array<Rect> = [];
		if (last <= first)
			return result;
		var cursor = map.seekHeight(minY.max(0.0));
		var index = cursor.index;
		var top = cursor.start.height;
		var span = cursor.start.span;
		var total = map.length;
		while (index < total && top < maxY && span < last) {
			for (segment in map.slice(index, (index + 64).min(total))) {
				if (top >= maxY || span >= last)
					break;
				var segSpan = segment.characters + segment.breaks;
				if (segment.hidden) {
					span += segSpan;
					index++;
					continue;
				}
				var segLimit = (span + segSpan).min(offsets.codepointCount);
				if (top + segment.height > minY && segLimit > first) {
					var segLayout = segment.layout;
					if (segment.gap || segLayout == null
						|| segment.hasRightToLeftText(rawSegmentText(segment, segLayout))) {
						return null;
					}
					var proj = segment.inlayProjection;
					var localFirst = first.max(span) - span;
					var localLast = last.min(segLimit) - span;
					if (localLast > localFirst) {
						var textEnd = segment.endsWithCr && segment.characters > 0
							? segment.characters - 1 : segment.characters;
						if (localFirst >= textEnd) {
							var visEol = proj != null ? proj.docToVisual(textEnd, true) : textEnd;
							var eolCaret = segLayout.caretAt(visEol, 0);
							if (eolCaret.direction == TextDirection.Rtl)
								return null;
							var topX = eolCaret.x + eolCaret.ascender * eolCaret.slope;
							var bottomX = eolCaret.x + eolCaret.descender * eolCaret.slope;
							var left = topX.min(bottomX);
							var right = topX.max(bottomX) + (textStyle.fontSize * 0.25).max(1.0);
							var rectTop = eolCaret.y + eolCaret.ascender;
							var rectBottom = eolCaret.y + eolCaret.descender;
							if (left.isFinite() && rectTop.isFinite() && right.isFinite()
								&& rectBottom.isFinite() && right > left && rectBottom > rectTop) {
								result.push(Rect(left, rectTop + top, right - left, rectBottom - rectTop));
							}
						} else {
							var endPos = localLast.min(textEnd);
							var visFirst = proj != null ? proj.docToVisual(localFirst, true) : localFirst;
							var visEnd = proj != null ? proj.docToVisual(endPos, false) : endPos;
							var startCaret = segLayout.caretAt(visFirst, 0);
							var endCaret = segLayout.caretAt(visEnd, 0);
							if (startCaret.direction == TextDirection.Rtl
								|| endCaret.direction == TextDirection.Rtl) {
								return null;
							}
							var startTopX = startCaret.x + startCaret.ascender * startCaret.slope;
							var startBottomX = startCaret.x + startCaret.descender * startCaret.slope;
							var endTopX = endCaret.x + endCaret.ascender * endCaret.slope;
							var endBottomX = endCaret.x + endCaret.descender * endCaret.slope;
							var left = startTopX.min(startBottomX).min(endTopX.min(endBottomX));
							var right = startTopX.max(startBottomX).max(endTopX.max(endBottomX));
							var rectTop = (startCaret.y + startCaret.ascender).min(endCaret.y + endCaret.ascender);
							var rectBottom = (startCaret.y + startCaret.descender).max(endCaret.y + endCaret.descender);
							if (left.isFinite() && rectTop.isFinite() && right.isFinite()
								&& rectBottom.isFinite() && right > left && rectBottom > rectTop) {
								result.push(Rect(left, rectTop + top, right - left, rectBottom - rectTop));
							}
						}
					}
				}
				top += segment.height;
				span += segSpan;
				index++;
			}
		}
		return result;
	}

	/** Whole-line decoration geometry from indexed visual rows in the viewport. */
	public function wholeLineRects(start:Int, end:Int, minY:Float, maxY:Float):Array<Rect> {
		ensureLive();
		if (start < 0 || end < start || end > offsets.codepointCount || maxY < minY)
			throw Exception("Whole-line range is outside the document");
		var result:Array<Rect> = [];
		var lineWidth = width.max(map.summary().width);
		for (visible in visibleSegments(minY, maxY)) {
			if (visible.end <= start || visible.start >= end)
				continue;
			var localStart = start.max(visible.start) - visible.start;
			var localEnd = end.min(visible.end) - visible.start;
			var proj = visible.segment.inlayProjection;
			var visStart = proj != null ? proj.docToVisual(localStart, true) : localStart;
			var visEnd = proj != null ? proj.docToVisual(localEnd, false).max(visStart) : localEnd;
			var records = visible.layout.lineRectBuffer(visStart, visEnd,
				minY - visible.top, maxY - visible.top);
			var lineCount = (records.length / TextLayout.lineRectRecordBytes).toInt();
			for (lineIndex in 0...lineCount) {
				var rect = TextLayout.lineRectAt(records, lineIndex * TextLayout.lineRectRecordBytes);
				result.push(Rect(0.0, visible.top + rect.y, lineWidth, rect.height));
			}
		}
		return result;
	}

	/** The text position at point (`x`, `y`) in document layout coordinates. */
	public function hitTest(x:Float, y:Float):TextPosition {
		ensureLive();
		if (map.length == 0)
			return TextPosition(0, 0);
		if (y >= map.summary().height)
			return TextPosition(lastVisibleEndOffset(), 0);
		var visible = segmentAtY(y);
		var hit = visible.layout.hitTest(x, y - visible.top);
		var proj = visible.segment.inlayProjection;
		var localDoc = proj != null ? proj.visualToDoc(hit.offset) : hit.offset;
		return TextPosition((localDoc + visible.start).clamp(visible.start, visible.end),
			hit.affinity);
	}

	/** Converts a shaped text position to its logical code-point offset. */
	public function offsetFromPosition(position:TextPosition):Int {
		ensureLive();
		if (position == null)
			throw Exception("Text position cannot be null");
		var visible = segmentAtOffset(position.offset, attachesBefore(position.affinity));
		var local = (position.offset - visible.start).clamp(0, visible.segment.characters);
		var proj = visible.segment.inlayProjection;
		var visLocal = proj != null ? proj.docToVisual(local, false) : local;
		var resolved = visible.layout.offsetFromPosition(TextPosition(visLocal, position.affinity));
		var docLocal = proj != null ? proj.visualToDoc(resolved) : resolved;
		return (docLocal + visible.start).clamp(visible.start, visible.end);
	}

	/** Where the caret at `position` is drawn. */
	public function caret(position:TextPosition):TextCaret {
		ensureLive();
		if (position == null)
			throw Exception("Text position cannot be null");
		return caretAt(position.offset, position.affinity);
	}

	@:allow(haxeon.ui.widgets.text.TextField)
	@:allow(haxeon.ui.widgets.text.TextEditorState)
	@:allow(haxeon.ui.widgets.text.TextDecoration)
	function caretAt(offset:Int, affinity:Int):TextCaret {
		ensureLive();
		var visible = segmentAtOffset(offset, attachesBefore(affinity));
		var local = (offset - visible.start).clamp(0, visible.segment.characters);
		var proj = visible.segment.inlayProjection;
		var visLocal = proj != null ? proj.docToVisual(local, false) : local;
		var value = visible.layout.caretAt(visLocal, affinity);
		return TextCaret(value.x, value.y + visible.top, value.ascender, value.descender,
			value.slope, value.direction);
	}

	/**
	 * Selection rectangles from `start` to `end`, clipped to `[minY, maxY]`.
	 * In virtualized mode, interior unrealized lines/gaps contribute merged whole-row
	 * summary rectangles instead of realizing thousands of off-screen lines.
	 */
	public function selectionRects(start:TextPosition, end:TextPosition,
			minY:Float = -1.0e30, maxY:Float = 1.0e30):Array<Rect> {
		ensureLive();
		if (start == null || end == null)
			throw Exception("Text selection endpoints cannot be null");
		if (!minY.isFinite() || !maxY.isFinite() || maxY < minY)
			throw Exception("Text selection geometry bounds are invalid");
		var startOffset = offsetFromPosition(start);
		var endOffset = offsetFromPosition(end);
		var forward = startOffset <= endOffset;
		var firstPosition = forward ? start : end;
		var lastPosition = forward ? end : start;
		var first = (forward ? startOffset : endOffset).clamp(0, offsets.codepointCount);
		var last = (forward ? endOffset : startOffset).clamp(0, offsets.codepointCount);
		if (first == last)
			return [];

		// Realize only the start and end segments (O(1)), never the unrealized interior.
		var firstVisible = segmentAtOffset(first, attachesBefore(firstPosition.affinity));
		var lastVisible = segmentAtOffset(last, true);
		var startIdx = firstVisible.index;
		var endIdx = lastVisible.index;
		if (endIdx < startIdx) {
			var swap = startIdx;
			startIdx = endIdx;
			endIdx = swap;
		}
		var result:Array<Rect> = [];
		var startCursor = map.at(startIdx);
		var top = startCursor.start.height;
		var segmentStart = startCursor.start.span;
		var runTop = -1.0;
		var runBottom = 0.0;
		var index = startIdx;
		while (index <= endIdx && top < maxY) {
			var batchEnd = (index + 64).min(endIdx + 1);
			for (item in map.slice(index, batchEnd)) {
				var itemSpan = item.characters + item.breaks;
				if (item.hidden) {
					segmentStart += itemSpan;
					index++;
					continue;
				}
				var itemHeight = item.height;
				var itemBottom = top + itemHeight;
				if (top >= maxY)
					break;
				if (itemBottom > minY) {
					var itemLayout = item.layout;
					if (item.gap || itemLayout == null) {
						var clippedTop = top.max(minY);
						var clippedBottom = itemBottom.min(maxY);
						if (clippedBottom > clippedTop) {
							if (runTop < 0.0)
								runTop = clippedTop;
							runBottom = clippedBottom;
						}
					} else {
						if (runTop >= 0.0) {
							result.push(Rect(0.0, runTop, fullWidth(), runBottom - runTop));
							runTop = -1.0;
						}
						var segEnd = segmentStart + item.characters;
						var localStart = first > segmentStart ? first : segmentStart;
						var localEnd = last < segEnd ? last : segEnd;
						if (localEnd > localStart) {
							var useFirst = localStart == first && firstPosition.offset >= segmentStart
								&& firstPosition.offset < segEnd;
							var useLast = localEnd == last && lastPosition.offset >= segmentStart
								&& lastPosition.offset <= segEnd;
							var proj = item.inlayProjection;
							var docStart = (useFirst ? firstPosition.offset : localStart) - segmentStart;
							var docEnd = (useLast ? lastPosition.offset : localEnd) - segmentStart;
							var visStart = proj != null ? proj.docToVisual(docStart, true) : docStart;
							var visEnd = proj != null ? proj.docToVisual(docEnd, false) : docEnd;
							var rects = itemLayout.selectionRects(TextPosition(visStart,
								useFirst ? firstPosition.affinity : 0),
								TextPosition(visEnd,
								useLast ? lastPosition.affinity : 0));
							for (rect in rects) {
								if (rect.y + top < maxY && rect.y + top + rect.height > minY)
									result.push(Rect(rect.x, rect.y + top, rect.width, rect.height));
							}
						}
					}
				}
				top = itemBottom;
				segmentStart += itemSpan;
				index++;
			}
		}
		if (runTop >= 0.0)
			result.push(Rect(0.0, runTop, fullWidth(), runBottom - runTop));
		return result;
	}

	/** Returns shaped grapheme rectangles paired with absolute document ranges. */
	public function selectionRangeRects(start:TextPosition, end:TextPosition,
			minY:Float = -1.0e30, maxY:Float = 1.0e30):Array<TextRangeRect> {
		ensureLive();
		if (start == null || end == null)
			throw Exception("Text selection endpoints cannot be null");
		if (!minY.isFinite() || !maxY.isFinite() || maxY < minY)
			throw Exception("Text selection geometry bounds are invalid");
		var startOffset = offsetFromPosition(start);
		var endOffset = offsetFromPosition(end);
		var forward = startOffset <= endOffset;
		var firstPosition = forward ? start : end;
		var lastPosition = forward ? end : start;
		var first = (forward ? startOffset : endOffset).clamp(0, offsets.codepointCount);
		var last = (forward ? endOffset : startOffset).clamp(0, offsets.codepointCount);
		var firstAffinity = firstPosition.affinity;
		var lastAffinity = lastPosition.affinity;
		if (first == last)
			return [];
		for (entry in rangeGeometryCache) {
			if (entry.start == firstPosition.offset && entry.end == lastPosition.offset
				&& entry.startAffinity == firstAffinity && entry.endAffinity == lastAffinity
				&& entry.minY == minY && entry.maxY == maxY) {
				return entry.rectangles.copy();
			}
		}
		var result:Array<TextRangeRect> = [];
		var firstVisible = segmentAtOffset(first, attachesBefore(firstAffinity));
		var lastVisible = segmentAtOffset(last, true);
		var lowY = minY.max(firstVisible.top);
		var highY = maxY.min(lastVisible.bottom);
		var probeWidth = map.summary().width.max(width);
		if (highY > lowY) {
			for (visible in visibleSegments(lowY, highY)) {
				var localStart = first > visible.start ? first : visible.start;
				var localEnd = last < visible.end ? last : visible.end;
				if (localEnd <= localStart)
					continue;
				var segLayout = visible.layout;
				var proj = visible.segment.inlayProjection;
				var segHeight = visible.bottom - visible.top;
				if (minY > visible.top || maxY < visible.bottom) {
					var visibleTop = (minY - visible.top).max(0.0);
					var visibleBottom = segHeight.min(maxY - visible.top);
					if (visibleBottom <= visibleTop)
						continue;
					var sampleTop = visibleBottom.min(visibleTop + 1.0);
					var sampleBottom = visibleTop.max(visibleBottom - 1.0);
					var topLeft = segLayout.hitTest(0.0, sampleTop).offset;
					var topRight = segLayout.hitTest(probeWidth, sampleTop).offset;
					var bottomLeft = segLayout.hitTest(0.0, sampleBottom).offset;
					var bottomRight = segLayout.hitTest(probeWidth, sampleBottom).offset;
					var visLen = proj != null ? proj.projectedLength : visible.segment.characters;
					var visibleStart = topLeft.min(topRight).min(bottomLeft.min(bottomRight)).clamp(0, visLen);
					var visibleEnd = topLeft.max(topRight).max(bottomLeft.max(bottomRight)).clamp(0, visLen);
					for (_ in 0...2) {
						if (visibleStart > 0)
							visibleStart = segLayout.previousGrapheme(visibleStart);
						if (visibleEnd < visLen)
							visibleEnd = segLayout.nextGrapheme(visibleEnd);
					}
					if (proj != null) {
						visibleStart = proj.visualToDoc(visibleStart);
						visibleEnd = proj.visualToDoc(visibleEnd);
					}
					var clippedStart = visible.start + visibleStart;
					var clippedEnd = visible.start + visibleEnd;
					if (localStart < clippedStart)
						localStart = clippedStart;
					if (localEnd > clippedEnd)
						localEnd = clippedEnd;
				}
				if (localEnd <= localStart)
					continue;
				var useFirst = localStart == first && firstPosition.offset >= visible.start
					&& firstPosition.offset < visible.end;
				var useLast = localEnd == last && lastPosition.offset >= visible.start
					&& lastPosition.offset <= visible.end;
				var docStart = (useFirst ? firstPosition.offset : localStart) - visible.start;
				var docEnd = (useLast ? lastPosition.offset : localEnd) - visible.start;
				var visStart = proj != null ? proj.docToVisual(docStart, true) : docStart;
				var visEnd = proj != null ? proj.docToVisual(docEnd, false) : docEnd;
				for (rect in segLayout.selectionRangeRects(TextPosition(visStart,
					useFirst ? firstAffinity : 0),
					TextPosition(visEnd,
					useLast ? lastAffinity : 0))) {
					var rStart = proj != null ? proj.visualToDoc(rect.start) : rect.start;
					var rEnd = proj != null ? proj.visualToDoc(rect.end) : rect.end;
					result.push(TextRangeRect(rStart + visible.start, rEnd + visible.start,
						rect.x, rect.y + visible.top, rect.width, rect.height, rect.visualLeftIsStart));
				}
			}
		}
		rangeGeometryCache.push(TextEditorRangeGeometryCache(firstPosition.offset, lastPosition.offset,
			firstAffinity, lastAffinity, minY, maxY, result.copy()));
		if (rangeGeometryCache.length > 2)
			rangeGeometryCache.shift();
		return result;
	}

	/** The offset of the grapheme after `offset`. */
	public function nextGrapheme(offset:Int):Int {
		ensureLive();
		var visible = segmentAtOffset(offset);
		var local = (offset - visible.start).clamp(0, visible.segment.characters);
		var proj = visible.segment.inlayProjection;
		var next = if (proj != null) {
			var vis = proj.docToVisual(local, true);
			proj.visualToDoc(visible.layout.nextGrapheme(vis));
		} else {
			visible.layout.nextGrapheme(local);
		};
		if (next == local && local >= visible.segment.characters && visible.segment.breaks == 1
			&& visible.end < offsets.codepointCount) {
			return visible.end + 1;
		}
		return (visible.start + next).clamp(visible.start, visible.end);
	}

	/** The offset of the grapheme before `offset`. */
	public function previousGrapheme(offset:Int):Int {
		ensureLive();
		var visible = segmentAtOffset(offset, true);
		var local = (offset - visible.start).clamp(0, visible.segment.characters);
		var proj = visible.segment.inlayProjection;
		var previous = if (proj != null) {
			var vis = proj.docToVisual(local, false);
			proj.visualToDoc(visible.layout.previousGrapheme(vis));
		} else {
			visible.layout.previousGrapheme(local);
		};
		if (previous == local && local == 0 && visible.start > 0)
			return visible.start - 1;
		return (visible.start + previous).clamp(visible.start, visible.end);
	}

	/** `offset` aligned back to the start of its grapheme cluster. */
	public function alignGrapheme(offset:Int):Int {
		ensureLive();
		var visible = segmentAtOffset(offset);
		var local = (offset - visible.start).clamp(0, visible.segment.characters);
		var proj = visible.segment.inlayProjection;
		var aligned = if (proj != null) {
			proj.visualToDoc(visible.layout.alignGrapheme(proj.docToVisual(local, false)));
		} else {
			visible.layout.alignGrapheme(local);
		};
		return (visible.start + aligned).clamp(visible.start, visible.end);
	}

	/** Start and end offsets of the word at `position`. */
	public function wordRange(position:TextPosition):Array<Int> {
		ensureLive();
		if (position == null)
			throw Exception("Word lookup requires a text position");
		var visible = segmentAtOffset(position.offset, attachesBefore(position.affinity));
		var local = (position.offset - visible.start).clamp(0, visible.segment.characters);
		var proj = visible.segment.inlayProjection;
		var visLocal = proj != null ? proj.docToVisual(local, false) : local;
		visible.layout.setCodeWordBoundaries(codeWordBoundaries);
		var range = visible.layout.wordRange(TextPosition(visLocal, position.affinity));
		var docStart = proj != null ? proj.visualToDoc(range[0]) : range[0];
		var docEnd = proj != null ? proj.visualToDoc(range[1]) : range[1];
		return [visible.start + docStart, visible.start + docEnd];
	}

	/** The word range containing code-point `offset`. */
	public function wordRangeAt(offset:Int):TextRange {
		ensureLive();
		var visible = segmentAtOffset(offset);
		var local = (offset - visible.start).clamp(0, visible.segment.characters);
		var proj = visible.segment.inlayProjection;
		var visLocal = proj != null ? proj.docToVisual(local, false) : local;
		visible.layout.setCodeWordBoundaries(codeWordBoundaries);
		var range = visible.layout.wordRangeAt(visLocal);
		var docStart = proj != null ? proj.visualToDoc(range.start) : range.start;
		var docEnd = proj != null ? proj.visualToDoc(range.end) : range.end;
		return TextRange(visible.start + docStart, visible.start + docEnd);
	}

	/** The visual line containing code-point `offset`, as wrapped or cut. */
	public function lineRangeAt(offset:Int):TextRange {
		ensureLive();
		var visible = segmentAtOffset(offset);
		var local = (offset - visible.start).clamp(0, visible.segment.characters);
		var proj = visible.segment.inlayProjection;
		var visLocal = proj != null ? proj.docToVisual(local, false) : local;
		var range = visible.layout.lineRangeAt(visLocal);
		var docStart = proj != null ? proj.visualToDoc(range.start) : range.start;
		var docEnd = proj != null ? proj.visualToDoc(range.end) : range.end;
		var end = visible.start + docEnd;
		if (end == visible.end && visible.segment.breaks == 1 && end < offsets.codepointCount)
			end++;
		return TextRange(visible.start + docStart, end);
	}

	function moveWordInSegment(visible:VisibleSegment, local:Int, direction:Int, macStyle:Bool):Int {
		visible.layout.setCodeWordBoundaries(codeWordBoundaries);
		var proj = visible.segment.inlayProjection;
		if (proj == null)
			return visible.layout.moveWord(local, direction, macStyle);
		var vis = proj.docToVisual(local, direction > 0);
		var moved = visible.layout.moveWord(vis, direction, macStyle);
		var docMoved = proj.visualToDoc(moved);
		var guard = proj.entries.length + 2;
		while (docMoved == local && guard > 0) {
			if (direction > 0 && moved >= proj.projectedLength)
				break;
			if (direction < 0 && moved <= 0)
				break;
			var nextMoved = visible.layout.moveWord(moved, direction, macStyle);
			if (nextMoved == moved)
				break;
			moved = nextMoved;
			docMoved = proj.visualToDoc(moved);
			guard--;
		}
		return docMoved;
	}

	/**
	 * The offset a word step from `offset` reaches (`direction` is -1 or 1).
	 * Crosses line breaks and cut-line piece boundaries smoothly.
	 */
	public function moveWord(offset:Int, direction:Int, macStyle:Bool = false):Int {
		ensureLive();
		if (direction != -1 && direction != 1)
			throw Exception("Text word movement arguments are invalid");
		var visible = segmentAtOffset(offset, direction < 0);
		var local = (offset - visible.start).clamp(0, visible.segment.characters);
		var moved = moveWordInSegment(visible, local, direction, macStyle);
		if (moved == local && local >= visible.segment.characters && direction > 0) {
			if (visible.segment.breaks == 1 && visible.end < offsets.codepointCount)
				return visible.end + 1;
			if (visible.segment.breaks == 0 && visible.index + 1 < map.length) {
				var nextSeg = segmentAtIndex(visible.index + 1);
				var nextMoved = moveWordInSegment(nextSeg, 0, 1, macStyle);
				return (nextSeg.start + nextMoved).clamp(nextSeg.start, nextSeg.end);
			}
		}
		if (moved == local && local == 0 && direction < 0) {
			if (visible.segment.lines == 1 && visible.start > 0)
				return visible.start - 1;
			if (visible.segment.lines == 0 && visible.index > 0) {
				var prevSeg = segmentAtIndex(visible.index - 1);
				var prevMoved = moveWordInSegment(prevSeg, prevSeg.segment.characters, -1, macStyle);
				return (prevSeg.start + prevMoved).clamp(prevSeg.start, prevSeg.end);
			}
		}
		return (visible.start + moved).clamp(visible.start, visible.end);
	}

	/**
	 * The offset a paragraph step from `offset` reaches (`direction` is -1 or 1).
	 * Uses O(log n) `TextDocumentBuffer` paragraph navigation without shaping skipped paragraphs.
	 */
	public function moveParagraph(offset:Int, direction:Int, macStyle:Bool = false):Int {
		ensureLive();
		if (direction != -1 && direction != 1)
			throw Exception("Text paragraph movement arguments are invalid");
		var value = offset.clamp(0, offsets.codepointCount);
		var line = offsets.paragraphIndexAtOffset(value);
		var range = offsets.paragraphRangeAtIndex(line);
		if (macStyle)
			return direction < 0 ? range.start : range.end;
		if (direction > 0)
			return range.end < offsets.codepointCount ? range.end + 1 : range.end;
		return line > 0 ? offsets.paragraphRangeAtIndex(line - 1).start : 0;
	}

	/** Currently realized segments vs total logical paragraphs. */
	public function shapedGroups():{shaped:Int, total:Int} {
		ensureLive();
		return {shaped: map.summary().realized, total: offsets.paragraphCount()};
	}

	/** How far content above `scrollAnchorY` moved since the last call as gaps or segments materialized. */
	public function takeScrollShift():Float {
		var shift = scrollShift;
		scrollShift = 0.0;
		return shift;
	}

	/** Whether this layout has been disposed. */
	public function isDisposed():Bool
		return disposed;

	/** Disposes every realized native `TextLayout` and releases internal caches. */
	public function dispose():Void {
		if (disposed)
			return;
		for (segment in realized) {
			var segLayout = segment.layout;
			if (segLayout != null) {
				segLayout.dispose();
				segment.layout = null;
				segment.inlayProjection = null;
				liveLayouts--;
			}
		}
		realized.truncate(0);
		instances.remove(this);
		clearRangeGeometryCache();
		inlays.dispose();
		folding.dispose();
		scratchColorBuffer.truncate(0);
		segmentColorBuffer.truncate(0);
		map.reset([]);
		disposed = true;
	}

	// --- Rebuilding, resizing, and incremental edits ---

	function resizeUnwrapped(nextWidth:Float):Void {
		width = nextWidth;
		oracle.wrapWidth = nextWidth;
		var items = map.slice(0, map.length);
		var anyReshaped = false;
		for (index in 0...items.length) {
			var segment = items[index];
			var segLayout = segment.layout;
			if (segment.gap || segLayout == null)
				continue;
			if (fitsWidth(segment, segLayout, nextWidth))
				continue;
			var raw = rawSegmentText(segment, segLayout);
			segment.inlayProjection = null;
			segLayout.update(raw, nextWidth, textStyle, styleFor(segment));
			segment.renderRanges = null;
			segment.hasRenderPackedRanges = false;
			segment.rowsCache = null;
			segment.hasFirstCaretY = false;
			measureSegment(segment, segLayout);
			map.refresh(index);
			anyReshaped = true;
		}
		clearRangeGeometryCache();
		geometryRevision++;
		if (anyReshaped && map.length > 0) {
			var first = map.get(0);
			var firstLayout = first.layout;
			if (!first.gap && firstLayout != null)
				captureBaseline(firstLayout);
		}
	}

	function rebuild(nextOffsets:TextDocumentBuffer, nextWidth:Float, mappedAnchor:Int,
			keepLayouts:Bool, rowsChanged:Bool):Void {
		var lineCount = nextOffsets.paragraphCount();
		var kept:Array<LayoutSegment> = keepLayouts ? map.slice(0, map.length) : [];
		if (map.summary().lines != lineCount)
			keepLayouts = false;
		if (!keepLayouts) {
			for (segment in realized) {
				var segLayout = segment.layout;
				if (segLayout != null) {
					segLayout.dispose();
					segment.layout = null;
					segment.inlayProjection = null;
					liveLayouts--;
				}
			}
			realized.truncate(0);
		}
		offsets = nextOffsets;
		width = nextWidth;
		layoutRevision = nextOffsets.revision;
		exact = nextOffsets.codepointCount <= exactLimit && lineCount <= exactLines;
		if (!probed)
			probe();
		oracle.wraps = paragraphStyle.wrap != TextWrap.None && width < 1.0e9;
		oracle.wrapWidth = width;
		clearRangeGeometryCache();
		coveredTop = 1.0;
		coveredBottom = 0.0;
		anchorOffset = mappedAnchor;
		scrollShift = 0.0;
		heightsChanged = false;
		geometryRevision++;
		if (rowsChanged)
			visualRowsRevision++;
		if (exact) {
			if (keepLayouts)
				reshapeAll(kept);
			else
				shapeAll();
			settleAnchor();
		} else {
			// O(1) open for BOTH unwrapped and wrapped large documents:
			// realize only line 0 (or piece 0 of a huge single line) for exact baseline & row height,
			// collapsing lines 1..N-1 into a single Gap leaf!
			var firstRange = nextOffsets.paragraphRangeAtIndex(0);
			var firstPieces = pieces(firstRange.start, firstRange.end - firstRange.start, 1, 1,
				TextDirection.Auto);
			var items:Array<LayoutSegment> = [];
			for (piece in firstPieces)
				items.push(piece);
			if (lineCount > 1) {
				var remainingLines = lineCount - 1;
				var remainingChars = (nextOffsets.codepointCount - (firstRange.end + 1)) - (remainingLines - 1);
				items.push(oracle.gap(remainingLines, remainingChars));
			}
			map.reset(items);
			// Shape piece 0 to calibrate exact rowHeight and baseline.
			var firstPiece = items[0];
			attach(firstPiece, nextOffsets.sliceCodepoints(firstRange.start,
				firstRange.start + firstPiece.characters));
			if (firstPiece.rows == 1 && firstPiece.height > 0.0) {
				oracle.rowHeight = firstPiece.height.max(minimumRowHeight);
				// Refresh the gap's initial height estimate using line 0's calibrated row height!
				if (items.length > 1) {
					var gapItem = items[items.length - 1];
					if (gapItem.gap) {
						var estRows = oracle.rows(gapItem.lines, gapItem.characters);
						gapItem.rows = estRows;
						gapItem.height = (estRows * oracle.rowHeight).max(1.0);
						map.refresh(items.length - 1);
					}
				}
			}
			var firstLayout = firstPiece.layout;
			if (firstLayout != null)
				captureBaseline(firstLayout);
			map.refresh(0);
			heightsChanged = false;
			if (viewportHeight > 0.0)
				realizeViewport();
		}
		folding.reclampAndSync(this);
	}

	function shapeAll():Void {
		var items:Array<LayoutSegment> = [];
		var lineCount = offsets.paragraphCount();
		for (line in 0...lineCount) {
			var range = offsets.paragraphRangeAtIndex(line);
			for (piece in shapedLine(range.start, range.end, line))
				items.push(piece);
		}
		map.reset(items);
	}

	function shapedLine(start:Int, end:Int, line:Int):Array<LayoutSegment> {
		var items = pieces(start, end - start, 1, 1, TextDirection.Auto);
		realizeNew(items, start, line);
		return items;
	}

	function realizeNew(items:Array<LayoutSegment>, start:Int, line:Int):Void {
		var offset = start;
		for (piece in items) {
			attach(piece, offsets.sliceCodepoints(offset, offset + piece.characters));
			var segLayout = piece.layout;
			if (line == 0 && piece.lines == 1 && segLayout != null)
				captureBaseline(segLayout);
			offset += piece.characters;
		}
	}

	function reshapeAll(items:Array<LayoutSegment>):Void {
		for (segment in items) {
			var segLayout = segment.layout;
			if (segLayout != null) {
				var raw = rawSegmentText(segment, segLayout);
				segment.inlayProjection = null;
				segLayout.update(raw, width, textStyle, styleFor(segment));
				segment.renderRanges = null;
				segment.hasRenderPackedRanges = false;
				segment.rowsCache = null;
				segment.hasFirstCaretY = false;
				measureSegment(segment, segLayout);
			}
		}
		if (items.length > 0) {
			var firstLayout = items[0].layout;
			if (firstLayout != null)
				captureBaseline(firstLayout);
		}
		map.reset(items);
	}

	function applyChange(nextOffsets:TextDocumentBuffer, change:ChangeDesc):Bool {
		var fromA:Array<Int> = [];
		var toA:Array<Int> = [];
		var toB:Array<Int> = [];
		change.forEachChange((a, b, _, d) -> {
			fromA.push(a);
			toA.push(b);
			toB.push(d);
		});
		if (fromA.length > 1 || change.length != map.summary().span - 1)
			return false;
		if (fromA.length == 0) {
			layoutRevision = nextOffsets.revision;
			return true;
		}
		replaceRange(nextOffsets, fromA[0], toA[0], toB[0], change.length);
		return true;
	}

	function replaceRange(nextOffsets:TextDocumentBuffer, oldStart:Int, oldEnd:Int, newEnd:Int,
			oldLength:Int):Void {
		var mappedAnchor = -1;
		if (anchorOffset >= 0) {
			var mapped = ChangeDesc.replacement(oldLength, oldStart, oldEnd, newEnd - oldStart)
				.mapPosition(anchorOffset, -1);
			mappedAnchor = mapped ?? -1;
		}
		var summary = map.summary();
		var startCursor = map.seekOffset(oldStart);
		var endCursor = oldEnd == oldStart ? startCursor : map.seekOffset(oldEnd);
		var first = startCursor.item;
		var last = endCursor.item;
		if (first == null || last == null) {
			rebuild(nextOffsets, width, mappedAnchor, false, true);
			return;
		}
		offsets = nextOffsets;
		layoutRevision = nextOffsets.revision;
		clearRangeGeometryCache();
		coveredTop = 1.0;
		coveredBottom = 0.0;
		anchorOffset = mappedAnchor;
		geometryRevision++;
		visualRowsRevision++;
		var sameItem = startCursor.index == endCursor.index;
		var itemStart = startCursor.start.span;
		if (sameItem && !first.gap && first.layout != null && oldEnd <= itemStart + first.characters
			&& nextOffsets.paragraphCount() == summary.lines) {
			editInPlace(startCursor.index, first, itemStart, startCursor.start.lines,
				startCursor.start.height, oldStart, oldEnd, newEnd);
			finishEdit();
			return;
		}
		var delta = nextOffsets.codepointCount - oldLength;
		if (!first.gap && !last.gap && !(first.lines == 1 && last.breaks == 1)) {
			replacePieces(startCursor.index, endCursor.index, first, last, itemStart,
				endCursor.start.span, delta);
			finishEdit();
			return;
		}
		replaceLines(nextOffsets, summary, oldStart, oldEnd, newEnd, delta);
		finishEdit();
	}

	function editInPlace(index:Int, segment:LayoutSegment, itemStart:Int, linesBefore:Int,
			segTop:Float, oldStart:Int, oldEnd:Int, newEnd:Int):Void {
		var oldHeight = segment.effectiveHeight();
		var characters = segment.characters + (newEnd - oldStart) - (oldEnd - oldStart);
		var content = offsets.sliceCodepoints(itemStart, itemStart + characters);
		var segLayout = segment.layout;
		if (segLayout == null)
			return;
		segment.inlayProjection = null;
		segLayout.update(content, width, textStyle, styleFor(segment));
		segment.renderRanges = null;
		segment.hasRenderPackedRanges = false;
		segment.rowsCache = null;
		segment.hasFirstCaretY = false;
		segment.characters = characters;
		segment.endsWithCr = content.endsWith("\r");
		measureSegment(segment, segLayout);
		segment.usedFrame = frame;
		map.refresh(index);
		var delta = segment.effectiveHeight() - oldHeight;
		if (delta != 0.0 && segTop + oldHeight <= scrollAnchorY + scrollShift + 0.01)
			scrollShift += delta;
		if (linesBefore == 0 && segment.lines == 1)
			captureBaseline(segLayout);
		if (segment.direction != TextDirection.Auto && segment.lines == 1)
			refreshDirection(index, itemStart);
		rebalance(index, index);
	}

	function replaceLines(nextOffsets:TextDocumentBuffer, summary:SegmentSummary, oldStart:Int,
			oldEnd:Int, newEnd:Int, delta:Int):Void {
		var firstLine = nextOffsets.paragraphIndexAtOffset(oldStart);
		var firstRange = nextOffsets.paragraphRangeAtIndex(firstLine);
		var newLastLine = nextOffsets.paragraphIndexAtOffset(newEnd);
		var newLastRange = nextOffsets.paragraphRangeAtIndex(newLastLine);
		var oldLastLine = newLastLine - (nextOffsets.paragraphCount() - summary.lines);
		var oldLastEnd = newLastRange.end - delta;
		var newLines = newLastLine - firstLine + 1;
		var newCharacters = (newLastRange.end - firstRange.start) - (newLines - 1);
		var startCursor = map.seekLine(firstLine);
		var endCursor = map.seekLine(oldLastLine);
		var startSegment = startCursor.item;
		var endSegment = endCursor.item;
		if (startSegment == null || endSegment == null) {
			rebuild(nextOffsets, width, anchorOffset, false, true);
			return;
		}
		var startIndex = startCursor.index;
		var endIndex = endCursor.index;
		var currentEnd:LayoutSegment = endSegment;
		while (!currentEnd.gap && currentEnd.breaks == 0) {
			endIndex++;
			currentEnd = map.get(endIndex);
		}
		var items:Array<LayoutSegment> = [];
		if (startSegment.gap && firstLine > startCursor.start.lines) {
			var before = firstLine - startCursor.start.lines;
			items.push(oracle.gap(before, firstRange.start - startCursor.start.span - before));
		}
		if (exact) {
			for (line in firstLine...newLastLine + 1) {
				var range = nextOffsets.paragraphRangeAtIndex(line);
				for (piece in shapedLine(range.start, range.end, line))
					items.push(piece);
			}
		} else {
			items.push(newLines == 1 && newCharacters <= LineCutter.threshold
				? oracle.line(newCharacters) : oracle.gap(newLines, newCharacters));
		}
		if (currentEnd.gap) {
			var lastLineOfItem = endCursor.start.lines + currentEnd.lines - 1;
			if (oldLastLine < lastLineOfItem) {
				var after = lastLineOfItem - oldLastLine;
				var itemEnd = endCursor.start.span + currentEnd.characters + currentEnd.lines;
				items.push(oracle.gap(after, itemEnd - (oldLastEnd + 1) - after));
			}
		}
		var removedItems = map.slice(startIndex, endIndex + 1);
		var oldBlockHeight = 0.0;
		for (removed in removedItems) {
			oldBlockHeight += removed.effectiveHeight();
			detach(removed);
		}
		var newBlockHeight = 0.0;
		for (added in items)
			newBlockHeight += added.effectiveHeight();
		map.replace(startIndex, endIndex + 1, items);
		var heightDelta = newBlockHeight - oldBlockHeight;
		if (heightDelta != 0.0) {
			heightsChanged = true;
			if (startCursor.start.height + oldBlockHeight <= scrollAnchorY + scrollShift + 0.01)
				scrollShift += heightDelta;
		}
		folding.reclampAndSync(this);
	}

	function replacePieces(startIndex:Int, endIndex:Int, first:LayoutSegment, last:LayoutSegment,
			firstStart:Int, lastStart:Int, delta:Int):Void {
		var lastEnd = lastStart + last.characters + delta;
		var parts = offsets.sliceCodepoints(firstStart, lastEnd).split("\n");
		var items:Array<LayoutSegment> = [];
		var offset = firstStart;
		var inherited = first.direction != TextDirection.Auto ? first.direction : last.direction;
		for (part in 0...parts.length) {
			var characters = parts[part].codePointCount();
			var startsLine = part == 0 ? first.lines : 1;
			var endsLine = part == parts.length - 1 ? last.breaks : 1;
			var direction = (part == 0 && first.lines == 0) || (part == parts.length - 1 && last.breaks == 0)
				? inherited : TextDirection.Auto;
			var created = pieces(offset, characters, startsLine, endsLine, direction);
			if (exact)
				realizeNew(created, offset, -1);
			for (piece in created)
				items.push(piece);
			offset += characters + 1;
		}
		for (removed in map.slice(startIndex, endIndex + 1))
			detach(removed);
		map.replace(startIndex, endIndex + 1, items);
		rebalance(startIndex, startIndex + items.length - 1);
	}

	function pieces(start:Int, characters:Int, startsLine:Int, endsLine:Int,
			inherited:TextDirection):Array<LayoutSegment> {
		if (characters <= LineCutter.threshold) {
			var single = oracle.piece(characters, startsLine, endsLine);
			single.direction = inherited;
			return [single];
		}
		var direction = paragraphStyle.direction != TextDirection.Auto ? paragraphStyle.direction
			: (inherited != TextDirection.Auto ? inherited
			: LineCutter.baseDirection(offsets, start, characters));
		var counts = LineCutter.cut(offsets, start, characters, direction);
		var result:Array<LayoutSegment> = [];
		for (index in 0...counts.length) {
			var piece = oracle.piece(counts[index], index == 0 ? startsLine : 0,
				index == counts.length - 1 ? endsLine : 0);
			piece.direction = direction;
			result.push(piece);
		}
		return result;
	}

	function rebalance(low:Int, high:Int):Void {
		var index = low > 0 ? low - 1 : 0;
		var end = high;
		while (index <= end && index < map.length) {
			var cursor = map.at(index);
			var piece = cursor.item;
			if (piece == null || piece.gap) {
				index++;
				continue;
			}
			if (piece.characters > LineCutter.threshold) {
				end += splitPiece(index, piece, cursor.start.span) - 1;
				continue;
			}
			if (piece.characters < LineCutter.minimum && (piece.lines == 0 || piece.breaks == 0)
				&& mergePiece(index, piece, cursor.start.span)) {
				end--;
				index = index > 0 ? index - 1 : 0;
				continue;
			}
			index++;
		}
	}

	function splitPiece(index:Int, piece:LayoutSegment, start:Int):Int {
		var items = pieces(start, piece.characters, piece.lines, piece.breaks, piece.direction);
		detach(piece);
		if (exact)
			realizeNew(items, start, -1);
		map.replace(index, index + 1, items);
		return items.length;
	}

	function mergePiece(index:Int, piece:LayoutSegment, start:Int):Bool {
		var joinPrevious = piece.lines == 0 && index > 0;
		var neighborIndex = joinPrevious ? index - 1 : index + 1;
		if (!joinPrevious && (piece.breaks != 0 || neighborIndex >= map.length))
			return false;
		var neighbor = map.get(neighborIndex);
		if (neighbor.gap || piece.characters + neighbor.characters > LineCutter.threshold)
			return false;
		var low = joinPrevious ? neighborIndex : index;
		var lowStart = joinPrevious ? start - neighbor.characters : start;
		var lead = joinPrevious ? neighbor : piece;
		var tail = joinPrevious ? piece : neighbor;
		var merged = oracle.piece(lead.characters + tail.characters, lead.lines, tail.breaks);
		merged.direction = piece.direction;
		detach(lead);
		detach(tail);
		if (exact)
			realizeNew([merged], lowStart, -1);
		map.replace(low, low + 2, [merged]);
		return true;
	}

	function refreshDirection(index:Int, start:Int):Void {
		if (paragraphStyle.direction != TextDirection.Auto)
			return;
		var first = map.get(index);
		var direction = LineCutter.baseDirection(offsets, start, first.characters);
		if (direction == first.direction)
			return;
		var position = index;
		var piece = first;
		var currentStart = start;
		while (true) {
			piece.direction = direction;
			detach(piece);
			if (exact)
				realizeNew([piece], currentStart, -1);
			map.refresh(position);
			currentStart += piece.characters;
			position++;
			if (piece.breaks != 0 || position >= map.length)
				break;
			piece = map.get(position);
			if (piece.gap)
				break;
		}
	}

	function finishEdit():Void {
		if (exact && (offsets.codepointCount > exactLimit * 2 || offsets.paragraphCount() > exactLines * 2)) {
			rebuild(offsets, width, anchorOffset, false, true);
			return;
		}
		if (exact) {
			settleAnchor();
			return;
		}
		if (viewportHeight > 0.0)
			realizeViewport();
		else if (heightsChanged)
			settleAnchor();
	}

	// --- Realization, measurement, and deterministic bounded eviction ---

	function probe():Void {
		var sample = "The quick brown fox jumps over the lazy dog";
		var style = ParagraphStyle(TextWrap.None, paragraphStyle.alignment, paragraphStyle.lineHeight,
			paragraphStyle.direction, paragraphStyle.tabWidth);
		var probeLayout = TextLayout.create(fonts, sample, 1.0e30, textStyle, style);
		var metrics = probeLayout.measure();
		var caretInfo = probeLayout.caretAt(0, 0);
		var lineHeight = paragraphStyle.lineHeight ?? 0.0;
		if (lineHeight <= 0.0)
			lineHeight = (caretInfo.descender - caretInfo.ascender).abs();
		minimumRowHeight = lineHeight.max(1.0);
		oracle.rowHeight = metrics.height.max(minimumRowHeight);
		oracle.seed(metrics.width / sample.codePointCount());
		if (!hasBaseline)
			captureBaseline(probeLayout);
		probeLayout.dispose();
		probed = true;
	}

	function captureBaseline(source:TextLayout):Void {
		var value = source.caretAt(0, 0).y;
		firstBaseline = value;
		hasBaseline = value.isFinite() && value >= 0.0;
	}

	function attach(segment:LayoutSegment, content:String):Void {
		if (liveLayouts >= globalLayoutBudget)
			releaseIdleLayouts();
		var created = TextLayout.create(fonts, content, width, textStyle, styleFor(segment));
		segment.layout = created;
		liveLayouts++;
		segment.endsWithCr = content.endsWith("\r");
		segment.renderColor = null;
		segment.renderRanges = null;
		segment.hasRenderPackedRanges = false;
		segment.rowsCache = null;
		segment.hasFirstCaretY = false;
		segment.usedFrame = frame;
		measureSegment(segment, created);
		realized.push(segment);
	}

	internal function styleFor(segment:LayoutSegment):ParagraphStyle
		return segment.direction == TextDirection.Auto ? paragraphStyle
			: paragraphStyle.withDirection(segment.direction);

	function detach(segment:LayoutSegment, countEviction:Bool = false):Void {
		var segLayout = segment.layout;
		if (segLayout == null)
			return;
		segLayout.dispose();
		segment.layout = null;
		segment.inlayProjection = null;
		segment.renderColor = null;
		segment.renderRanges = null;
		segment.hasRenderPackedRanges = false;
		liveLayouts--;
		if (countEviction)
			evictedCount++;
		realized.remove(segment);
	}

	internal function measureSegment(segment:LayoutSegment, segLayout:TextLayout):Void {
		var metrics = segLayout.measure();
		var measuredHeight = metrics.height.max(minimumRowHeight);
		if ((measuredHeight - segment.height).abs() > 0.01)
			heightsChanged = true;
		segment.height = measuredHeight;
		segment.width = metrics.width;
		segment.measured = true;
		segment.rows = (measuredHeight / oracle.rowHeight).round().toInt().max(1);
		if (segment.rows == 1 && oracle.wantsSamples() && segment.characters >= 4) {
			var endOffset = segment.inlayProjection != null
				? segment.inlayProjection.projectedLength : segment.characters;
			oracle.learn(segLayout.caretAt(endOffset, 0).x.abs(), segment.characters);
		}
	}

	function realizeAt(index:Int, segment:LayoutSegment, start:Int, line:Int, segTop:Float):Void {
		var oldHeight = segment.effectiveHeight();
		var oldMapWidth = map.summary().width;
		attach(segment, offsets.sliceCodepoints(start, start + segment.characters));
		map.refresh(index);
		var segLayout = segment.layout;
		if (line == 0 && segment.lines == 1 && segLayout != null)
			captureBaseline(segLayout);
		var delta = segment.effectiveHeight() - oldHeight;
		if (delta != 0.0) {
			if (segTop + oldHeight <= scrollAnchorY + scrollShift + 0.01)
				scrollShift += delta;
			geometryRevision++;
			visualRowsRevision++;
			clearRangeGeometryCache();
		} else if (!segment.hidden && segment.width > oldMapWidth) {
			geometryRevision++;
		}
	}

	/** Expands `count` logical lines out of `gap`, preserving scrollAnchorY stability even in wrapped mode. */
	function expandGap(index:Int, gap:LayoutSegment, startSpan:Int, startLine:Int, gapTop:Float,
			firstLocal:Int, count:Int):Int {
		var anchorY = scrollAnchorY + scrollShift;
		var gapStraddlesAnchor = gapTop < anchorY && gapTop + gap.height > anchorY;
		var anchorLocal = 0;
		var anchorFrac = 0.0;
		if (gapStraddlesAnchor) {
			var perLineBefore = gap.height / gap.lines;
			var exactLocal = (anchorY - gapTop) / perLineBefore;
			anchorLocal = exactLocal.floor().toInt().clamp(0, gap.lines - 1);
			anchorFrac = exactLocal - anchorLocal;
		}
		var firstLine = startLine + firstLocal;
		var lastLine = firstLine + count - 1;
		var firstRange = offsets.paragraphRangeAtIndex(firstLine);
		var lastRange = lastLine == firstLine ? firstRange : offsets.paragraphRangeAtIndex(lastLine);
		var items:Array<LayoutSegment> = [];
		var first = 0;
		if (firstLocal > 0) {
			items.push(oracle.gap(firstLocal, firstRange.start - startSpan - firstLocal));
			first = 1;
		}
		for (line in firstLine...lastLine + 1) {
			var range = line == firstLine ? firstRange
				: (line == lastLine ? lastRange : offsets.paragraphRangeAtIndex(line));
			for (piece in pieces(range.start, range.end - range.start, 1, 1, TextDirection.Auto))
				items.push(piece);
		}
		var after = gap.lines - firstLocal - count;
		if (after > 0) {
			var itemEnd = startSpan + gap.characters + gap.lines;
			items.push(oracle.gap(after, itemEnd - (lastRange.end + 1) - after));
		}
		var newTotalHeight = 0.0;
		for (item in items)
			newTotalHeight += item.height;
		map.replace(index, index + 1, items);
		var totalDelta = newTotalHeight - gap.height;
		if (totalDelta.abs() > 0.001) {
			heightsChanged = true;
			geometryRevision++;
			visualRowsRevision++;
			clearRangeGeometryCache();
			if (gapTop + gap.height <= anchorY + 0.01) {
				scrollShift += totalDelta;
			} else if (gapStraddlesAnchor) {
				var targetLine = startLine + anchorLocal;
				var cursorY = gapTop;
				var cursorLine = startLine;
				var newAnchorY = anchorY;
				for (item in items) {
					var itemEndLine = cursorLine + item.lines;
					if (targetLine < itemEndLine) {
						var itemPerLine = item.lines > 0 ? item.height / item.lines : item.height;
						newAnchorY = cursorY + ((targetLine - cursorLine) + anchorFrac) * itemPerLine;
						break;
					}
					cursorY += item.height;
					cursorLine = itemEndLine;
				}
				var shiftDelta = newAnchorY - anchorY;
				if (shiftDelta.abs() > 0.001)
					scrollShift += shiftDelta;
			}
		}
		return index + first;
	}

	function ensureRealized(minY:Float, maxY:Float):Void {
		if (exact || maxY <= minY)
			return;
		var restart = true;
		var passes = 0;
		while (restart && passes < 4096) {
			passes++;
			restart = false;
			var cursor = map.seekHeight(minY.max(0.0));
			var index = cursor.index;
			var top = cursor.start.height;
			var span = cursor.start.span;
			var line = cursor.start.lines;
			var total = map.length;
			while (index < total && top < maxY && !restart) {
				var batch = map.slice(index, (index + 64).min(total));
				for (segment in batch) {
					if (top >= maxY)
						break;
					if (segment.hidden) {
						span += segment.characters + segment.breaks;
						line += segment.lines;
						index++;
						continue;
					}
					if (segment.gap) {
						var perLine = segment.height / segment.lines;
						var firstLocal = ((minY.max(top) - top) / perLine).floor().toInt().clamp(0,
							segment.lines - 1);
						var lastLocal = (((maxY.min(top + segment.height) - top) / perLine).ceil().toInt() - 1)
							.clamp(firstLocal, segment.lines - 1);
						expandGap(index, segment, span, line, top, firstLocal,
							(lastLocal - firstLocal + 1).min(gapExpansion));
						restart = true;
						break;
					}
					if (segment.layout == null)
						realizeAt(index, segment, span, line, top);
					segment.usedFrame = frame;
					top += segment.height;
					span += segment.characters + segment.breaks;
					line += segment.lines;
					index++;
				}
			}
		}
	}

	internal function visibleSegments(minY:Float, maxY:Float):Array<VisibleSegment> {
		ensureRealized(minY, maxY);
		if (heightsChanged)
			settleAnchor();
		var result:Array<VisibleSegment> = [];
		var cursor = map.seekHeight(minY.max(0.0));
		var index = cursor.index;
		var top = cursor.start.height;
		var span = cursor.start.span;
		var line = cursor.start.lines;
		var total = map.length;
		while (index < total && top < maxY) {
			for (segment in map.slice(index, (index + 64).min(total))) {
				if (top >= maxY)
					break;
				var segLayout = segment.layout;
				if (!segment.gap && !segment.hidden && segLayout != null) {
					segment.usedFrame = frame;
					result.push(VisibleSegment(segment, segLayout, index, top, span,
						segment.lines == 0 ? line - 1 : line));
				}
				top += segment.effectiveHeight();
				span += segment.characters + segment.breaks;
				line += segment.lines;
				index++;
			}
		}
		return result;
	}

	function segmentAtOffset(offset:Int, previous:Bool = false):VisibleSegment {
		var value = offset.clamp(0, offsets.codepointCount);
		var found:Null<VisibleSegment> = null;
		while (found == null) {
			var cursor = map.seekOffset(value);
			var segment = cursor.item;
			if (segment == null) {
				cursor = map.at(map.length - 1);
				segment = cursor.item;
			}
			if (segment == null)
				throw Exception("Segment map is unexpectedly empty");
			if (segment.gap) {
				var line = offsets.paragraphIndexAtOffset(value);
				expandGap(cursor.index, segment, cursor.start.span, cursor.start.lines,
					cursor.start.height, line - cursor.start.lines, 1);
				continue;
			}
			if (previous && segment.lines == 0 && value == cursor.start.span && cursor.index > 0) {
				cursor = map.at(cursor.index - 1);
				segment = cursor.item;
				if (segment == null)
					throw Exception("Segment map is unexpectedly empty");
			}
			if (segment.layout == null)
				realizeAt(cursor.index, segment, cursor.start.span, cursor.start.lines, cursor.start.height);
			segment.usedFrame = frame;
			var segLayout = segment.layout;
			if (segLayout == null)
				throw Exception("Failed to realize segment layout");
			found = VisibleSegment(segment, segLayout, cursor.index, cursor.start.height, cursor.start.span,
				segment.lines == 0 ? cursor.start.lines - 1 : cursor.start.lines);
		}
		afterOnDemand();
		return found;
	}

	function segmentAtIndex(index:Int):VisibleSegment {
		var cursor = map.at(index);
		var segment = cursor.item;
		if (segment == null || segment.gap)
			throw Exception("Expected a non-gap segment at index " + index);
		if (segment.layout == null)
			realizeAt(cursor.index, segment, cursor.start.span, cursor.start.lines, cursor.start.height);
		segment.usedFrame = frame;
		var segLayout = segment.layout;
		if (segLayout == null)
			throw Exception("Failed to realize segment layout");
		afterOnDemand();
		return VisibleSegment(segment, segLayout, cursor.index, cursor.start.height, cursor.start.span,
			segment.lines == 0 ? cursor.start.lines - 1 : cursor.start.lines);
	}

	static inline function attachesBefore(affinity:Int):Bool
		return affinity != 2 && affinity != 3;

	function lastVisibleEndOffset():Int {
		if (folding.isEmpty() || map.length == 0)
			return offsets.codepointCount;
		var index = map.length - 1;
		while (index >= 0) {
			final cursor = map.at(index);
			final seg = cursor.item;
			if (seg != null && !seg.hidden)
				return (cursor.start.span + seg.characters).clamp(0, offsets.codepointCount);
			index--;
		}
		return offsets.codepointCount;
	}

	internal function segmentAtY(y:Float):VisibleSegment {
		var found:Null<VisibleSegment> = null;
		var attempts = 0;
		while (found == null) {
			attempts++;
			var cursor = y <= 0.0 ? map.at(0) : map.seekHeight(y);
			var segment = cursor.item;
			if (segment == null) {
				cursor = map.at(map.length - 1);
				segment = cursor.item;
			}
			if (segment == null)
				throw Exception("Segment map is unexpectedly empty");
			if (segment.hidden) {
				var scan = cursor.index;
				while (scan < map.length && map.get(scan).hidden)
					scan++;
				if (scan >= map.length) {
					scan = cursor.index - 1;
					while (scan >= 0 && map.get(scan).hidden)
						scan--;
				}
				if (scan >= 0 && scan < map.length) {
					cursor = map.at(scan);
					segment = cursor.item;
				}
				if (segment == null)
					throw Exception("Segment map is unexpectedly empty");
			}
			if (segment.gap) {
				var perLine = segment.height / segment.lines;
				var local = ((y - cursor.start.height) / perLine).floor().toInt().clamp(0, segment.lines - 1);
				var expandedIndex = expandGap(cursor.index, segment, cursor.start.span, cursor.start.lines,
					cursor.start.height, local, 1);
				if (attempts >= 12) {
					cursor = map.at(expandedIndex);
					segment = cursor.item;
					if (segment == null)
						throw Exception("Segment map is unexpectedly empty");
				} else {
					continue;
				}
			}
			if (segment.layout == null)
				realizeAt(cursor.index, segment, cursor.start.span, cursor.start.lines, cursor.start.height);
			segment.usedFrame = frame;
			var segLayout = segment.layout;
			if (segLayout == null)
				throw Exception("Failed to realize segment layout");
			found = VisibleSegment(segment, segLayout, cursor.index, cursor.start.height, cursor.start.span,
				segment.lines == 0 ? cursor.start.lines - 1 : cursor.start.lines);
		}
		afterOnDemand();
		return found;
	}

	function afterOnDemand():Void {
		if (heightsChanged)
			settleAnchor();
		if (!exact && realized.length > maxRealizedLayouts)
			evictUnused();
	}

	function realizeViewport():Void {
		frame++;
		var visibleHeight = viewportHeight > 0.0 ? viewportHeight : defaultViewport;
		var before = scrollDirection < 0 ? 0.75 * viewportMargin
			: (scrollDirection > 0 ? 0.25 * viewportMargin : 0.5 * viewportMargin);
		var top = viewportTop - before;
		var bottom = viewportTop + visibleHeight + viewportMargin - before;
		for (_ in 0...5) {
			ensureRealized(top, bottom);
			var applied = settleAnchor();
			if (applied == 0.0)
				break;
			top += applied;
			bottom += applied;
		}
		coveredTop = top;
		coveredBottom = bottom;
		evictUnused();
	}

	/**
	 * Deterministically evicts LRU layouts beyond `maxRealizedLayouts`, immediately
	 * calling `layout.dispose()` while retaining measured `(rows, height, width)`
	 * and cached visual rows in the `SegmentMap`.
	 */
	function evictUnused():Void {
		if (exact)
			return;
		var budget = maxRealizedLayouts.max(16);
		var excess = realized.length - budget;
		if (excess <= 0)
			return;
		evictOlderThan(frame, excess);
	}

	function evictOlderThan(minFrame:Int, limit:Int):Void {
		if (limit <= 0)
			return;
		var candidates:Array<EvictionCandidate> = [];
		var totalRealized = map.summary().realized;
		for (ordinal in 0...totalRealized) {
			var cursor = map.seekRealized(ordinal);
			var segment = cursor.item;
			if (segment != null && segment.usedFrame < minFrame)
				candidates.push(EvictionCandidate(cursor.index, segment));
		}
		candidates.sort((a, b) -> std.Comparison.compare(a.segment.usedFrame, b.segment.usedFrame));
		var toEvict = limit.min(candidates.length);
		for (position in 0...toEvict) {
			var candidate = candidates[position];
			// Retain measured rows/height/width on the segment, disposing only the native TextLayout.
			detach(candidate.segment, true);
			map.refresh(candidate.index);
		}
	}

	internal function releaseIdleLayouts():Void {
		for (round in 0...2) {
			for (other in instances) {
				if (other != this && !other.disposed) {
					if (!other.exact)
						other.evictOlderThan(other.frame + round, 1000000);
					if (liveLayouts >= globalLayoutBudget && other.inlays.hasCachedLayouts())
						other.inlays.clear();
				}
			}
		}
		if (liveLayouts >= globalLayoutBudget && !exact)
			evictOlderThan(frame, 1000000);
	}

	// --- Scroll anchoring ---

	function captureAnchor():Void {
		anchorOffset = -1;
		var cursor = map.seekHeight(viewportTop + anchorOffsetY);
		var segment = cursor.item;
		if (segment == null)
			return;
		if (segment.hidden) {
			var scan = cursor.index;
			while (scan < map.length && map.get(scan).hidden)
				scan++;
			if (scan < map.length) {
				cursor = map.at(scan);
				segment = cursor.item;
			}
			if (segment == null)
				return;
		}
		if (!segment.gap) {
			anchorOffset = cursor.start.span;
			anchorTop = cursor.start.height;
			return;
		}
		var perLine = segment.height / segment.lines;
		var local = ((viewportTop + anchorOffsetY - cursor.start.height) / perLine).floor().toInt()
			.clamp(0, segment.lines - 1);
		anchorOffset = offsets.paragraphRangeAtIndex(cursor.start.lines + local).start;
		anchorTop = cursor.start.height + local * perLine;
	}

	function settleAnchor():Float {
		heightsChanged = false;
		if (anchorOffset < 0)
			return 0.0;
		var value = anchorOffset.clamp(0, offsets.codepointCount);
		var cursor = map.seekOffset(value);
		var segment = cursor.item;
		if (segment == null)
			return 0.0;
		var top = cursor.start.height;
		if (segment.gap && !segment.hidden) {
			var line = offsets.paragraphIndexAtOffset(value);
			top += (line - cursor.start.lines) * (segment.height / segment.lines);
		}
		var difference = top - anchorTop;
		if (difference.abs() <= 1.0)
			return 0.0;
		var next = (viewportTop + difference.round()).max(0.0);
		var applied = next - viewportTop;
		viewportTop = next;
		anchorTop += applied;
		scrollAnchorY = next;
		var callback = onScrollAdjust;
		if (applied != 0.0 && callback != null) {
			scrollShift = 0.0;
			callback(applied);
		}
		return applied;
	}

	// --- Visual row helpers ---

	function segmentVisualRows(segment:LayoutSegment):Array<SegmentVisualRow> {
		var cached = segment.rowsCache;
		if (cached != null)
			return cached;
		var segLayout = segment.layout;
		if (segLayout == null) {
			// Unrealized or evicted segment without cached rows: synthesize estimated/measured row spans.
			var rowCount = segment.rows.max(1);
			var rowH = segment.height / rowCount;
			var result:Array<SegmentVisualRow> = [];
			var span = segment.characters + segment.breaks;
			for (i in 0...rowCount) {
				var rowStart = i == 0 ? 0 : span;
				result.push(SegmentVisualRow(rowStart, span, i * rowH, (i + 1) * rowH));
			}
			return result;
		}
		var length = segment.characters;
		var span = length + segment.breaks;
		if (length == 0) {
			var empty = [SegmentVisualRow(0, span, 0.0, segment.height)];
			segment.rowsCache = empty;
			return empty;
		}
		if (paragraphStyle.wrap == TextWrap.None) {
			var single = [SegmentVisualRow(0, span, 0.0, segment.height)];
			segment.rowsCache = single;
			return single;
		}
		var proj = segment.inlayProjection;
		var visLen = proj != null ? proj.projectedLength : length;
		var records = segLayout.lineRectBuffer(0, visLen, -1.0e30, 1.0e30);
		var lineCount = (records.length / TextLayout.lineRectRecordBytes).toInt();
		var rows:Array<SegmentVisualRow> = [];
		for (index in 0...lineCount) {
			var rect = TextLayout.lineRectAt(records, index * TextLayout.lineRectRecordBytes);
			var hit = segLayout.hitTest(rect.x + rect.width / 2, rect.y + rect.height / 2);
			var range = segLayout.lineRangeAt(hit.offset);
			var docStart = proj != null ? proj.visualToDoc(range.start) : range.start;
			var docEnd = proj != null ? proj.visualToDoc(range.end) : range.end;
			rows.push(SegmentVisualRow(docStart, docEnd, rect.y, rect.y + rect.height));
		}
		if (rows.length == 0) {
			rows.push(SegmentVisualRow(0, span, 0.0, segment.height));
		} else {
			for (index in 0...rows.length) {
				var nextStart = index + 1 < rows.length ? rows[index + 1].start : span;
				if (rows[index].end < nextStart) {
					rows[index] = SegmentVisualRow(rows[index].start, nextStart, rows[index].top,
						rows[index].bottom);
				}
			}
		}
		segment.rowsCache = rows;
		return rows;
	}

	// --- Painting helpers ---

	internal function groups(visible:Array<VisibleSegment>):Array<Array<VisibleSegment>> {
		var result:Array<Array<VisibleSegment>> = [];
		var index = 0;
		while (index < visible.length) {
			var end = (index + segmentsPerGroup).min(visible.length);
			var group:Array<VisibleSegment> = [];
			var previous:Null<VisibleSegment> = null;
			for (position in index...end) {
				var current = visible[position];
				if (previous != null && current.index != previous.index + 1) {
					end = position;
					break;
				}
				group.push(current);
				previous = current;
			}
			result.push(group);
			index = end;
		}
		return result;
	}

	function updateSegmentColor(visible:VisibleSegment, color:Color):Void {
		var segment = visible.segment;
		var previous = segment.renderColor;
		if (previous == null || !std.Equality.equals(previous, color)) {
			visible.layout.setColor(color);
			segment.renderColor = color;
		}
	}

	function clearForegroundRanges(visible:VisibleSegment):Void {
		var segment = visible.segment;
		var previous = segment.renderRanges;
		var previousPacked = segment.renderPackedRanges;
		var hadPacked = segment.hasRenderPackedRanges && previousPacked != null
			&& previousPacked.length > 0;
		if ((previous != null && previous.length > 0) || hadPacked) {
			segmentColorBuffer.truncate(0);
			visible.layout.setColorRunsPacked(segmentColorBuffer);
		}
		segment.renderRanges = null;
		segment.hasRenderPackedRanges = false;
	}

	function foregroundRanges(group:Array<VisibleSegment>,
			provider:(Int, Int) -> Array<TextPaintRun>):Array<TextPaintRun> {
		var ranges:Array<TextPaintRun> = [];
		var supplied = provider(group[0].start, group[group.length - 1].end);
		if (supplied == null)
			throw Exception("Text foreground provider returned null");
		var previousEnd = 0;
		for (range in supplied) {
			if (range == null || range.start < previousEnd)
				throw Exception("Text foreground ranges must be sorted and disjoint");
			previousEnd = range.end;
			ranges.push(range);
		}
		return ranges;
	}

	function applyForegroundRanges(visible:VisibleSegment, ranges:Array<TextPaintRun>,
			firstRange:Int):Void {
		var segment = visible.segment;
		var proj = segment.inlayProjection;
		segment.hasRenderPackedRanges = false;
		var local:Array<TextPaintRun> = [];
		var index = firstRange;
		while (index < ranges.length && ranges[index].start < visible.end) {
			var range = ranges[index];
			var start = range.start.max(visible.start);
			var end = range.end.min(visible.end);
			if (start < end) {
				if (proj != null) {
					var vs = proj.docToVisual(start - visible.start, true);
					var ve = proj.docToVisual(end - visible.start, false);
					if (ve > vs)
						local.push(range.withRange(vs, ve));
				} else if (visible.start == 0 && start == range.start && end == range.end)
					local.push(range);
				else
					local.push(range.withRange(start - visible.start, end - visible.start));
			}
			index++;
		}
		var previous = segment.renderRanges;
		var changed = previous == null || previous.length != local.length;
		if (!changed && previous != null) {
			for (position in 0...local.length) {
				var before = previous[position];
				var after = local[position];
				if (before.start != after.start || before.end != after.end || !before.samePaint(after)) {
					changed = true;
					break;
				}
			}
		}
		if (changed) {
			visible.layout.setPaintRuns(local);
			segment.renderRanges = local;
		}
	}

	function applyPackedGroupRanges(group:Array<VisibleSegment>,
			provider:(Int, Int, Array<Int>) -> Void, color:Color, canvas:Canvas):Void {
		var groupStart = group[0].start;
		var groupEnd = group[group.length - 1].end;
		var buffer = scratchColorBuffer;
		buffer.truncate(0);
		provider(groupStart, groupEnd, buffer);
		var suppliedLength = buffer.length;
		if (suppliedLength % 3 != 0) {
			buffer.truncate(0);
			throw Exception("Packed text foreground ranges must contain (start, end, rgba32) triplets");
		}
		var previousEnd = 0;
		var validatePos = 0;
		while (validatePos < suppliedLength) {
			var rangeStart = buffer[validatePos];
			var rangeEnd = buffer[validatePos + 1];
			if (rangeStart < previousEnd || rangeEnd <= rangeStart) {
				buffer.truncate(0);
				throw Exception("Text foreground ranges must be sorted and disjoint");
			}
			previousEnd = rangeEnd;
			validatePos += 3;
		}
		var rangePos = 0;
		for (visible in group) {
			var segment = visible.segment;
			var proj = segment.inlayProjection;
			if (segment.characters == 0 && proj == null)
				continue;
			updateSegmentColor(visible, color);
			segment.renderRanges = null;
			while (rangePos < suppliedLength && buffer[rangePos + 1] <= visible.start)
				rangePos += 3;
			var localBuffer = segmentColorBuffer;
			localBuffer.truncate(0);
			var scan = rangePos;
			while (scan < suppliedLength && buffer[scan] < visible.end) {
				var start = buffer[scan] > visible.start ? buffer[scan] : visible.start;
				var end = buffer[scan + 1] < visible.end ? buffer[scan + 1] : visible.end;
				if (start < end) {
					var ls = start - visible.start;
					var le = end - visible.start;
					if (proj != null) {
						ls = proj.docToVisual(ls, true);
						le = proj.docToVisual(le, false);
					}
					if (le > ls) {
						localBuffer.push(ls);
						localBuffer.push(le);
						localBuffer.push(buffer[scan + 2]);
					}
				}
				scan += 3;
			}
			var writePos = localBuffer.length;
			var cached = segment.renderPackedRanges;
			var changed = !segment.hasRenderPackedRanges || cached == null || cached.length != writePos;
			if (!changed && cached != null) {
				for (index in 0...writePos) {
					if (cached[index] != localBuffer[index]) {
						changed = true;
						break;
					}
				}
			}
			if (changed) {
				visible.layout.setColorRunsPacked(localBuffer);
				var target:Array<Int>;
				if (cached == null) {
					target = [];
					segment.renderPackedRanges = target;
				} else {
					target = cached;
				}
				var targetLength = target.length;
				for (index in 0...writePos) {
					if (index < targetLength)
						target[index] = localBuffer[index];
					else
						target.push(localBuffer[index]);
				}
				if (target.length > writePos)
					target.truncate(writePos);
				segment.hasRenderPackedRanges = true;
			}
			localBuffer.truncate(0);
			canvas.drawText(visible.layout, 0.0, visible.top);
		}
		buffer.truncate(0);
	}

	function fitsWidth(segment:LayoutSegment, segLayout:TextLayout, nextWidth:Float):Bool {
		if (segLayout.width == nextWidth)
			return true;
		if (paragraphStyle.wrap != TextWrap.None || paragraphStyle.alignment != TextAlignment.Start)
			return false;
		return switch paragraphStyle.direction {
			case TextDirection.Ltr: true;
			case TextDirection.Rtl: false;
			case _: !segment.hasRightToLeftText(rawSegmentText(segment, segLayout));
		};
	}

	static function stylesDiffer(aText:TextStyle, bText:TextStyle, aPara:ParagraphStyle,
			bPara:ParagraphStyle):Bool
		return aText.font != bText.font || aText.fontSize != bText.fontSize
			|| aText.letterSpacing != bText.letterSpacing || aText.fontWeight != bText.fontWeight
			|| aText.fontStyle != bText.fontStyle || aPara.wrap != bPara.wrap
			|| aPara.alignment != bPara.alignment || aPara.lineHeight != bPara.lineHeight
			|| aPara.direction != bPara.direction || aPara.tabWidth != bPara.tabWidth;

	function fullWidth():Float
		return width < 1.0e8 ? width : map.summary().width.max(1.0);

	function ensureLive():Void {
		if (disposed)
			throw Exception("Editor layout has been disposed");
	}

	internal function clearRangeGeometryCache():Void
		rangeGeometryCache = [];

	internal inline function bumpGeometryRevision():Void
		geometryRevision++;

	internal inline function bumpVisualRowsRevision():Void
		visualRowsRevision++;
}

/** A realized segment paired with its document coordinates and live native layout. */
internal class VisibleSegment {
	public final bottom:Float;
	public final end:Int;

	public function new(public final segment:LayoutSegment, public final layout:TextLayout, public final index:Int,
			public final top:Float, public final start:Int,
			public final line:Int) {
		bottom = top + segment.effectiveHeight();
		end = start + segment.characters;
	}
}

private class EvictionCandidate {

	public function new(public final index:Int, public final segment:LayoutSegment) {}
}

/** Cached selection geometry for one active editor range and viewport. */
private class TextEditorRangeGeometryCache {

	public function new(public final start:Int, public final end:Int, public final startAffinity:Int,
			public final endAffinity:Int, public final minY:Float,
			public final maxY:Float, public final rectangles:Array<TextRangeRect>) {}
}

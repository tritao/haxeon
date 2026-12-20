package haxeon.canvas;

import haxeon.canvas.TextStyle.*;

import nativekit.ffi.NativeKitCanvas;
import std.bytes.Bytes;

/** A shaped text layout resource with a stable handle and mutable UTF-8 content. */
class TextLayout extends CanvasResource {
	/** The text laid out. */
	public private(set) var text:String;

	/** The width it wraps at. */
	public private(set) var width:Float;

	/** Its font, size and letter spacing. */
	public var textStyle:TextStyle;

	/** Its wrapping, alignment and line spacing. */
	public var paragraphStyle:ParagraphStyle;
	// Canonical grapheme geometry is stable until shaping changes. Bound the cache
	// for standalone long-line layouts as well as editor paragraph chunks.
	static inline var maximumCachedGraphemes = 8192;
	// Single-threaded FFI scratch buffers reused across calls so paint run updates allocate nothing in steady state.
	static final paintRunPool:Array<nkcanvas_text_paint_run> = [];
	static final paintRunScratch:Array<nkcanvas_text_paint_run> = [];
	static final colorScratch:nkcanvas_color = new nkcanvas_color();
	var graphemeGeometry:Null<Map<Int, TextRangeRect>> = null;
	var cachedGraphemes = 0;

	function clearGraphemeGeometry():Void {
		var geometry = graphemeGeometry;
		if (geometry != null) geometry.clear();
		cachedGraphemes = 0;
	}

	override public function dispose():Void {
		clearGraphemeGeometry();
		super.dispose();
	}

	private function new(value:nkcanvas_resource, text:String, width:Float, textStyle:TextStyle,
			paragraphStyle:ParagraphStyle) {
		super(value);
		this.text = text;
		this.width = width;
		this.textStyle = textStyle;
		this.paragraphStyle = paragraphStyle;
	}

	/** `text` shaped and wrapped at `width`. Throws when `width` is not positive. */
	public static function create(fonts:FontCollection, text:String, width:Float,
			?textStyle:TextStyle, ?paragraphStyle:ParagraphStyle):TextLayout {
		if (width <= 0.0)
			throw Exception("Text layout arguments are invalid");
		var actualText = text == null ? "" : text;
		var actualTextStyle = textStyle == null ? TextStyle() : textStyle;
		var actualParagraphStyle = paragraphStyle == null ? ParagraphStyle() : paragraphStyle;
		var made = NativeKitCanvas.nkcanvas_text_layout_create_styled(fonts.nativeHandle(), actualText, width,
			nativeTextStyle(actualTextStyle), nativeParagraphStyle(actualParagraphStyle));
		CanvasResult.check(made.status, "textLayout.create");
		return TextLayout(made.out_layout, actualText, width, actualTextStyle, actualParagraphStyle);
	}

	/**
	 * `text` shaped from `runs`, which cover it in order (an empty text takes one run from 0 to 0), and wrapped at
	 * `width`. Its `textStyle` is the first run's. A layout of more than one style cannot be edited in place. Throws
	 * when `width` is not positive.
	 */
	public static function createRuns(fonts:FontCollection, text:String, width:Float, runs:Array<TextShapingRun>,
			?paragraphStyle:ParagraphStyle):TextLayout {
		if (width <= 0.0 || runs == null || runs.length == 0)
			throw Exception("Text layout arguments are invalid");
		var actualText = text == null ? "" : text;
		var actualParagraphStyle = paragraphStyle == null ? ParagraphStyle() : paragraphStyle;
		var made = NativeKitCanvas.nkcanvas_text_layout_create_runs(fonts.nativeHandle(), actualText, width,
			nativeShapingRuns(runs), nativeParagraphStyle(actualParagraphStyle));
		CanvasResult.check(made.status, "textLayout.createRuns");
		return TextLayout(made.out_layout, actualText, width, runs[0].style, actualParagraphStyle);
	}

	/** Re-shapes this layout from shaping runs, as `createRuns` makes one, keeping its native resource handle. */
	public function updateRuns(value:String, newWidth:Float, runs:Array<TextShapingRun>,
			paragraph:ParagraphStyle):Void {
		if (newWidth <= 0.0 || runs == null || runs.length == 0 || paragraph == null)
			throw Exception("Text layout update arguments are invalid");
		var actualText = value == null ? "" : value;
		CanvasResult.check(NativeKitCanvas.nkcanvas_text_layout_update_runs(nativeHandle(), actualText, newWidth,
			nativeShapingRuns(runs), nativeParagraphStyle(paragraph)), "textLayout.updateRuns");
		clearGraphemeGeometry();
		text = actualText;
		width = newWidth;
		textStyle = runs[0].style;
		paragraphStyle = paragraph;
	}

	// Single-threaded FFI scratch for shaping runs, as for paint runs: native reads them only during the call.
	static final shapingRunPool:Array<nkcanvas_text_run> = [];
	static final shapingRunScratch:Array<nkcanvas_text_run> = [];
	static final shapingStyleScratch:nkcanvas_text_style = new nkcanvas_text_style();

	/** `runs` as native runs, in a scratch array valid until the next call. */
	@:allow(haxeon.ui.LayoutSession)
	static function nativeShapingRuns(runs:Array<TextShapingRun>):Array<nkcanvas_text_run> {
		shapingRunScratch.truncate(0);
		for (index in 0...runs.length) {
			var run = runs[index];
			if (index == shapingRunPool.length)
				shapingRunPool.push(new nkcanvas_text_run());
			var nativeRun = shapingRunPool[index];
			nativeRun.set_start(run.start);
			nativeRun.set_end(run.end);
			writeTextStyle(shapingStyleScratch, run.style);
			nativeRun.set_style(shapingStyleScratch);
			nativeRun.set_object_width(run.objectWidth);
			nativeRun.set_object_height(run.objectHeight);
			shapingRunScratch.push(nativeRun);
		}
		return shapingRunScratch;
	}

	/** Re-shapes this layout without replacing its native resource handle. */
	public function setText(value:String):Void {
		var actualText = value == null ? "" : value;
		CanvasResult.check(NativeKitCanvas.nkcanvas_text_layout_set_text(nativeHandle(), actualText),
			"textLayout.setText");
		clearGraphemeGeometry();
		text = actualText;
	}

	/** Sets the color used when this retained layout is drawn. */
	public function setColor(value:Color):Void {
		writeColor(colorScratch, value);
		CanvasResult.check(NativeKitCanvas.nkcanvas_text_layout_set_color(nativeHandle(), colorScratch),
			"textLayout.setColor");
	}

	/** Replaces the sorted, disjoint paint runs without shaping the text again. Offsets are code points; a shaped
	 * cluster takes the run at its first code point. An empty array clears them; updating text or layout also does.
	 */
	public function setPaintRuns(runs:Array<TextPaintRun>):Void {
		if (runs == null)
			throw Exception("Text paint runs cannot be null");
		paintRunScratch.truncate(0);
		var previousEnd = 0;
		for (index in 0...runs.length) {
			var run = runs[index];
			if (run == null || run.start < previousEnd) {
				paintRunScratch.truncate(0);
				throw Exception("Text paint runs must be sorted and disjoint");
			}
			var nativeRun = pooledPaintRun(index);
			nativeRun.set_start(run.start);
			nativeRun.set_end(run.end);
			var paint = run.paint;
			var flags = paint.decoration.bits;
			var color = paint.color;
			if (color != null) {
				flags |= NativeKitCanvas.CanvasTextPaintFlag.Color.rawValue;
				writeColor(colorScratch, color);
				nativeRun.set_color(colorScratch);
			}
			var decorationColor = paint.decorationColor;
			if (decorationColor != null) {
				flags |= NativeKitCanvas.CanvasTextPaintFlag.DecorationColor.rawValue;
				writeColor(colorScratch, decorationColor);
				nativeRun.set_decoration_color(colorScratch);
			}
			var mark = paint.mark;
			if (mark != null) {
				flags |= NativeKitCanvas.CanvasTextPaintFlag.Mark.rawValue;
				writeColor(colorScratch, mark);
				nativeRun.set_mark_color(colorScratch);
			}
			nativeRun.set_flags(flags);
			paintRunScratch.push(nativeRun);
			previousEnd = run.end;
		}
		var status = NativeKitCanvas.nkcanvas_text_layout_set_paint_runs(nativeHandle(), paintRunScratch);
		paintRunScratch.truncate(0);
		CanvasResult.check(status, "textLayout.setPaintRuns");
	}

	/** Replaces the paint runs with runs that only color, from a flat buffer of `(start, end, rgba32)` triplets.
	 * Each color is packed as `(r << 24) | (g << 16) | (b << 8) | a` (see `Color.toRgbaInt`).
	 * An empty array clears them. Updating text/layout also clears them.
	 */
	public function setColorRunsPacked(packed:Array<Int>):Void {
		if (packed == null)
			throw Exception("Text color runs cannot be null");
		if (packed.length % 3 != 0)
			throw Exception("Packed text color runs must contain (start, end, rgba32) triplets");
		paintRunScratch.truncate(0);
		var previousEnd = 0;
		var runIndex = 0;
		var offset = 0;
		var length = packed.length;
		while (offset < length) {
			var start = packed[offset];
			var end = packed[offset + 1];
			var rgba32 = packed[offset + 2];
			if (start < previousEnd || end <= start) {
				paintRunScratch.truncate(0);
				throw Exception("Text color runs must be sorted and disjoint");
			}
			var nativeRun = pooledPaintRun(runIndex);
			nativeRun.set_start(start);
			nativeRun.set_end(end);
			nativeRun.set_flags(NativeKitCanvas.CanvasTextPaintFlag.Color.rawValue);
			writePackedColor(colorScratch, rgba32);
			nativeRun.set_color(colorScratch);
			paintRunScratch.push(nativeRun);
			previousEnd = end;
			runIndex++;
			offset += 3;
		}
		var status = NativeKitCanvas.nkcanvas_text_layout_set_paint_runs(nativeHandle(), paintRunScratch);
		paintRunScratch.truncate(0);
		CanvasResult.check(status, "textLayout.setColorRunsPacked");
	}

	// A pooled native run, its flags cleared, so a run reused from an earlier call carries no stale bits.
	static function pooledPaintRun(index:Int):nkcanvas_text_paint_run {
		if (index == paintRunPool.length)
			paintRunPool.push(new nkcanvas_text_paint_run());
		var run = paintRunPool[index];
		run.set_flags(0);
		return run;
	}

	static inline function writeColor(target:nkcanvas_color, value:Color):Void {
		target.set_red(value.red);
		target.set_green(value.green);
		target.set_blue(value.blue);
		target.set_alpha(value.alpha);
	}

	static inline function writePackedColor(target:nkcanvas_color, rgba32:Int):Void {
		target.set_red(((rgba32 >>> 24) & 0xff) / 255.0);
		target.set_green(((rgba32 >>> 16) & 0xff) / 255.0);
		target.set_blue(((rgba32 >>> 8) & 0xff) / 255.0);
		target.set_alpha((rgba32 & 0xff) / 255.0);
	}

	/** Physical x positions per codepoint boundary for a single-row terminal grid.
	 * Empty positions restore natural spacing; text updates clear the projection.
	 */
	public function setGridPositions(positions:Array<Float>):Void {
		if (positions == null) throw Exception("Text grid positions cannot be null");
		var bytes = Bytes.alloc(positions.length * 4);
		for (index in 0...positions.length) bytes.setFloat(index * 4, positions[index]);
		CanvasResult.check(NativeKitCanvas.nkcanvas_text_layout_set_grid_positions(nativeHandle(), bytes),
			"textLayout.setGridPositions");
		clearGraphemeGeometry();
	}

	/** Re-shapes this retained layout with new content, width, or semantic styles. */
	public function update(value:String, newWidth:Float, style:TextStyle,
			paragraph:ParagraphStyle):Void {
		if (newWidth <= 0.0 || style == null || paragraph == null)
			throw Exception("Text layout update arguments are invalid");
		var actualText = value == null ? "" : value;
		var ownedTextStyle = style;
		var ownedParagraphStyle = paragraph;
		CanvasResult.check(NativeKitCanvas.nkcanvas_text_layout_update(nativeHandle(), actualText, newWidth,
			nativeTextStyle(ownedTextStyle), nativeParagraphStyle(ownedParagraphStyle)), "textLayout.update");
		clearGraphemeGeometry();
		text = actualText;
		width = newWidth;
		textStyle = ownedTextStyle;
		paragraphStyle = ownedParagraphStyle;
	}

	/** Applies a codepoint replacement to the retained layout. */
	public function edit(start:Int, end:Int, replacement:String, nextText:String):Void {
		if (start < 0 || end < start || replacement == null || nextText == null)
			throw Exception("Text layout edit arguments are invalid");
		CanvasResult.check(NativeKitCanvas.nkcanvas_text_layout_edit(nativeHandle(), start, end, replacement),
			"textLayout.edit");
		clearGraphemeGeometry();
		text = nextText;
	}

	@:allow(haxeon.ui.LayoutSession)
	static function nativeTextStyle(style:TextStyle):nkcanvas_text_style {
		var result = new nkcanvas_text_style();
		writeTextStyle(result, style);
		return result;
	}

	@:allow(haxeon.ui.LayoutSession)
	static function writeTextStyle(result:nkcanvas_text_style, style:TextStyle):Void {
		result.set_family(style.font);
		result.set_font_size(style.fontSize);
		result.set_letter_spacing(style.letterSpacing);
		result.set_font_weight(style.fontWeight.value);
		result.set_font_style(style.fontStyle);
	}

	@:allow(haxeon.ui.LayoutSession)
	static function nativeParagraphStyle(style:ParagraphStyle):nkcanvas_paragraph_style {
		var result = new nkcanvas_paragraph_style();
		writeParagraphStyle(result, style);
		return result;
	}

	@:allow(haxeon.ui.LayoutSession)
	static function writeParagraphStyle(result:nkcanvas_paragraph_style, style:ParagraphStyle):Void {
		result.set_line_height(style.lineHeight == null ? 0.0 : style.lineHeight);
		if (style.tabWidth < 0) throw Exception("Tab width cannot be negative");
		result.set_tab_width(style.tabWidth);
		result.set_wrap(style.wrap);
		result.set_alignment(style.alignment);
		result.set_direction(style.direction);
	}

	/** The area the laid-out text covers. */
	public function measure():TextMetrics {
		var measured = NativeKitCanvas.nkcanvas_text_layout_measure(nativeHandle());
		CanvasResult.check(measured.status, "textLayout.measure");
		return TextMetrics(measured.out_metrics.get_x(), measured.out_metrics.get_y(),
			measured.out_metrics.get_width(),
			measured.out_metrics.get_height());
	}

	/** The position nearest (`x`, `y`), for placing a caret. */
	public function hitTest(x:Float, y:Float):TextPosition {
		var hit = NativeKitCanvas.nkcanvas_text_layout_hit_test(nativeHandle(), x, y);
		CanvasResult.check(hit.status, "textLayout.hitTest");
		return TextPosition(hit.out_position.get_offset(), hit.out_position.get_affinity());
	}

	/** Converts a shaped caret position into the editor's code-point insertion offset. */
	public function offsetFromPosition(position:TextPosition):Int {
		if (position == null)
			throw Exception("Text position cannot be null");
		var result = NativeKitCanvas.nkcanvas_text_layout_position_offset(nativeHandle(),
			nativePosition(position));
		CanvasResult.check(result.status, "textLayout.positionOffset");
		return result.out_offset;
	}

	/** Returns the code-point range for the word surrounding a hit-tested position. */
	public function wordRange(position:TextPosition):Array<Int> {
		if (position == null)
			throw Exception("Word lookup requires a text position");
		var result = NativeKitCanvas.nkcanvas_text_layout_word_range(nativeHandle(), nativePosition(position));
		CanvasResult.check(result.status, "textLayout.wordRange");
		return [result.out_start, result.out_end];
	}

	var codeWordBoundaries:Bool = false;

	/** Select identifier and punctuation runs; ordinary text defaults to prose words. */
	public function setCodeWordBoundaries(enabled:Bool):Void {
		if (codeWordBoundaries == enabled) return;
		CanvasResult.check(NativeKitCanvas.nkcanvas_text_layout_set_code_word_boundaries(nativeHandle(),
			enabled ? 1 : 0),
			"textLayout.setCodeWordBoundaries");
		codeWordBoundaries = enabled;
	}

	static function nativePosition(position:TextPosition):nkcanvas_text_position {
		var result = new nkcanvas_text_position();
		result.set_offset(position.offset);
		result.set_affinity(position.affinity);
		return result;
	}

	/** Where the caret at `position` is drawn. */
	public function caret(position:TextPosition):TextCaret
		return caretAt(position.offset, position.affinity);

	/** Internal scalar boundary for callers that already hold a position's components. */
	@:allow(haxeon.ui.widgets.text.TextEditorLayout)
	function caretAt(offset:Int, affinity:Int):TextCaret {
		var caret = new nkcanvas_text_position();
		caret.set_offset(offset);
		caret.set_affinity(affinity);
		var result = NativeKitCanvas.nkcanvas_text_layout_caret(nativeHandle(), caret);
		CanvasResult.check(result.status, "textLayout.caret");
		return TextCaret(result.out_caret.get_x(), result.out_caret.get_y(), result.out_caret.get_ascender(),
			result.out_caret.get_descender(), result.out_caret.get_slope(), result.out_caret.get_direction());
	}

	/** Returns grapheme-aware visual rectangles for a code-point selection. */
	public function selectionRects(start:TextPosition, end:TextPosition):Array<Rect> {
		if (start == null || end == null)
			throw Exception("Text selection endpoints cannot be null");
		var nativeStart = new nkcanvas_text_position();
		nativeStart.set_offset(start.offset);
		nativeStart.set_affinity(start.affinity);
		var nativeEnd = new nkcanvas_text_position();
		nativeEnd.set_offset(end.offset);
		nativeEnd.set_affinity(end.affinity);
		var result = NativeKitCanvas.nkcanvas_text_layout_get_selection_rects(nativeHandle(), nativeStart, nativeEnd);
		CanvasResult.check(result.status, "textLayout.selectionRects");
		var bytes:Bytes = result.out_buffer;
		var recordBytes = 20;
		if (bytes.length % recordBytes != 0)
			throw Exception("Text selection geometry contains a truncated rectangle");
		var rectangles:Array<Rect> = [];
		for (index in 0...(bytes.length / recordBytes).toInt()) {
			var offset = index * recordBytes;
			if (bytes.getInt32(offset) != recordBytes)
				throw Exception("Text selection geometry returned an unsupported record size");
			rectangles.push(Rect(readFloat(bytes, offset + 4), readFloat(bytes, offset + 8),
				readFloat(bytes, offset + 12), readFloat(bytes, offset + 16)));
		}
		return rectangles;
	}

	/** Logical rectangles for visual rows intersecting a text and vertical range. */
	public function lineRects(start:Int, end:Int, minY:Float, maxY:Float):Array<Rect> {
		var bytes = lineRectBuffer(start, end, minY, maxY);
		var rectangles:Array<Rect> = [];
		for (index in 0...(bytes.length / lineRectRecordBytes).toInt())
			rectangles.push(lineRectAt(bytes, index * lineRectRecordBytes));
		return rectangles;
	}

	// Internal consumers can read the native records directly without constructing a boxed Rect array.
	@:allow(haxeon.ui.widgets.text.TextEditorLayout)
	static inline final lineRectRecordBytes:Int = 20;

	@:allow(haxeon.ui.widgets.text.TextEditorLayout)
	function lineRectBuffer(start:Int, end:Int, minY:Float, maxY:Float):Bytes {
		if (start < 0 || end < start || !minY.isFinite() || !maxY.isFinite() || maxY < minY)
			throw Exception("Text line rectangle arguments are invalid");
		var result = NativeKitCanvas.nkcanvas_text_layout_get_line_rects(nativeHandle(), start, end, minY, maxY);
		CanvasResult.check(result.status, "textLayout.lineRects");
		var bytes:Bytes = result.out_buffer;
		if (bytes.length % lineRectRecordBytes != 0)
			throw Exception("Text line geometry contains a truncated rectangle");
		for (index in 0...(bytes.length / lineRectRecordBytes).toInt())
			if (bytes.getInt32(index * lineRectRecordBytes) != lineRectRecordBytes)
				throw Exception("Text line geometry returned an unsupported record size");
		return bytes;
	}

	@:allow(haxeon.ui.widgets.text.TextEditorLayout)
	static inline function lineRectAt(bytes:Bytes, offset:Int):Rect
		return Rect(readFloat(bytes, offset + 4), readFloat(bytes, offset + 8),
			readFloat(bytes, offset + 12), readFloat(bytes, offset + 16));

	/** Returns range-aware rectangles for each grapheme covered by a selection. */
	public function selectionRangeRects(start:TextPosition, end:TextPosition):Array<TextRangeRect> {
		if (start == null || end == null)
			throw Exception("Text selection endpoints cannot be null");
		nativeHandle();
		if (cachedGraphemes >= maximumCachedGraphemes) clearGraphemeGeometry();
		// Affinity identifies a visual glyph edge; tags must use logical insertion offsets.
		var startOffset = offsetFromPosition(start), endOffset = offsetFromPosition(end);
		var forward = startOffset <= endOffset;
		var first = forward ? startOffset : endOffset;
		var last = forward ? endOffset : startOffset;
		if (first == last)
			return [];
		var firstPosition = forward ? start : end;
		var lastPosition = forward ? end : start;
		var result:Array<TextRangeRect> = [];
		var cursor = first;
		while (cursor < last) {
			var geometry = graphemeGeometry;
			var cached = geometry == null ? null : geometry.get(cursor);
			var canonicalStart = cursor != first || (firstPosition.offset == cursor && firstPosition.affinity == 0);
			if (cached != null && cached.end <= last && canonicalStart
				&& (cached.end != last || (lastPosition.offset == last && lastPosition.affinity == 0))) {
				result.push(cached);
				cursor = cached.end;
				continue;
			}
			var next = nextGrapheme(cursor);
			var wholeGrapheme = next <= last;
			if (next <= cursor)
				next = cursor + 1;
			if (next > last)
				next = last;
			var startCaret = caret(cursor == first ? firstPosition : TextPosition(cursor, 0));
			var endCaret = caret(next == last ? lastPosition : TextPosition(next, 0));
			var startTopX = startCaret.x + startCaret.ascender * startCaret.slope;
			var startBottomX = startCaret.x + startCaret.descender * startCaret.slope;
			var endTopX = endCaret.x + endCaret.ascender * endCaret.slope;
			var endBottomX = endCaret.x + endCaret.descender * endCaret.slope;
			var left = startTopX.min(startBottomX).min(endTopX.min(endBottomX));
			var right = startTopX.max(startBottomX).max(endTopX.max(endBottomX));
			var top = (startCaret.y + startCaret.ascender).min(endCaret.y + endCaret.ascender);
			var bottom = (startCaret.y + startCaret.descender).max(endCaret.y + endCaret.descender);
			if (left.isFinite() && top.isFinite() && right.isFinite() && bottom.isFinite()
				&& right > left && bottom > top)
				{
				var rect = TextRangeRect(cursor, next, left, top, right - left, bottom - top,
					startCaret.direction != TextDirection.Rtl);
				result.push(rect);
				if (wholeGrapheme && canonicalStart && cached == null && cachedGraphemes < maximumCachedGraphemes
					&& (next != last || (lastPosition.offset == last && lastPosition.affinity == 0))) {
					if (geometry == null) {
						geometry = Map();
						graphemeGeometry = geometry;
					}
					geometry.set(cursor, rect);
					cachedGraphemes++;
				}
			}
			cursor = next;
		}
		return result;
	}

	/** Returns the next grapheme boundary at or after a code-point offset. */
	public function nextGrapheme(offset:Int):Int {
		if (offset < 0)
			throw Exception("Text position cannot be negative");
		var result = NativeKitCanvas.nkcanvas_text_layout_next_grapheme(nativeHandle(), offset);
		CanvasResult.check(result.status, "textLayout.nextGrapheme");
		return result.out_offset;
	}

	/** Returns the previous grapheme boundary at or before a code-point offset. */
	public function previousGrapheme(offset:Int):Int {
		if (offset < 0)
			throw Exception("Text position cannot be negative");
		var result = NativeKitCanvas.nkcanvas_text_layout_previous_grapheme(nativeHandle(), offset);
		CanvasResult.check(result.status, "textLayout.previousGrapheme");
		return result.out_offset;
	}

	/** Aligns a code-point offset to its nearest grapheme boundary. */
	public function alignGrapheme(offset:Int):Int {
		if (offset < 0)
			throw Exception("Text position cannot be negative");
		var result = NativeKitCanvas.nkcanvas_text_layout_align_grapheme(nativeHandle(), offset);
		CanvasResult.check(result.status, "textLayout.alignGrapheme");
		return result.out_offset;
	}

	/** Returns Skribidi's word range containing a code-point offset. */
	public function wordRangeAt(offset:Int):TextRange {
		if (offset < 0)
			throw Exception("Text position cannot be negative");
		var result = NativeKitCanvas.nkcanvas_text_layout_word_range_at(nativeHandle(), offset);
		CanvasResult.check(result.status, "textLayout.wordRangeAt");
		return TextRange(result.out_start, result.out_end);
	}

	/** Returns the visual line range containing a code-point offset. */
	public function lineRangeAt(offset:Int):TextRange {
		if (offset < 0)
			throw Exception("Text position cannot be negative");
		var result = NativeKitCanvas.nkcanvas_text_layout_line_range_at(nativeHandle(), offset);
		CanvasResult.check(result.status, "textLayout.lineRangeAt");
		return TextRange(result.out_start, result.out_end);
	}

	/** Moves to a word boundary using Control-arrow or macOS Option-arrow conventions. */
	public function moveWord(offset:Int, direction:Int, macStyle:Bool = false):Int {
		if (offset < 0 || (direction != -1 && direction != 1))
			throw Exception("Text word movement arguments are invalid");
		var behavior:NativeKitCanvas.TextNavigationBehavior = macStyle
			? NativeKitCanvas.TextNavigationBehavior.Macos : NativeKitCanvas.TextNavigationBehavior.Standard;
		var result = NativeKitCanvas.nkcanvas_text_layout_move_word(nativeHandle(), offset,
			direction, behavior);
		CanvasResult.check(result.status, "textLayout.moveWord");
		return result.out_offset;
	}

	/** Moves to a paragraph boundary using Control-arrow or macOS Option-arrow conventions. */
	public function moveParagraph(offset:Int, direction:Int, macStyle:Bool = false):Int {
		if (offset < 0 || (direction != -1 && direction != 1))
			throw Exception("Text paragraph movement arguments are invalid");
		var behavior:NativeKitCanvas.TextNavigationBehavior = macStyle
			? NativeKitCanvas.TextNavigationBehavior.Macos : NativeKitCanvas.TextNavigationBehavior.Standard;
		var result = NativeKitCanvas.nkcanvas_text_layout_move_paragraph(nativeHandle(), offset,
			direction, behavior);
		CanvasResult.check(result.status, "textLayout.moveParagraph");
		return result.out_offset;
	}

	static inline function readFloat(bytes:Bytes, offset:Int):Float {
		var value = bytes.getFloat(offset);
		if (!value.isFinite())
			throw Exception("Text selection geometry contains a non-finite value");
		return value;
	}
}

/** Bounds returned by TextLayout.measure. */
struct TextMetrics implements Equatable {
	/** The covered area's left edge. */
	public final x:Float;

	/** Its top edge. */
	public final y:Float;

	/** Its width. */
	public final width:Float;

	/** Its height. */
	public final height:Float;

	/** A measured area. */
	public function new(x:Float, y:Float, width:Float, height:Float) {
		this.x = x;
		this.y = y;
		this.width = width;
		this.height = height;
	}
}

/** A Unicode code-point caret position. */
class TextPosition {
	/** The character offset. */
	public final offset:Int;

	/** Which side of a line break the caret sits on at `offset`; pass it back as given. */
	public final affinity:Int;

	/** A position. */
	public function new(offset:Int, affinity:Int) {
		this.offset = offset;
		this.affinity = affinity;
	}
}

/** An ordered code-point range returned by a text layout query. */
class TextRange {
	/** Its first character. */
	public final start:Int;

	/** The character after its last. */
	public final end:Int;

	/** The characters from `start` to `end`. */
	public function new(start:Int, end:Int) {
		this.start = start;
		this.end = end;
	}
}

/** Visual rectangle associated with an absolute code-point range. */
struct TextRangeRect {
	/** The first character the rectangle covers. */
	public final start:Int;

	/** The character after the last. */
	public final end:Int;

	/** Its left edge. */
	public final x:Float;

	/** Its top edge. */
	public final y:Float;

	/** Its width. */
	public final width:Float;

	/** Its height. */
	public final height:Float;
	/** Whether the visual left edge corresponds to the range start. */
	public final visualLeftIsStart:Bool;

	/** A rectangle covering part of a range on one line. */
	public function new(start:Int, end:Int, x:Float, y:Float, width:Float, height:Float,
			visualLeftIsStart:Bool = true) {
		this.start = start;
		this.end = end;
		this.x = x;
		this.y = y;
		this.width = width;
		this.height = height;
		this.visualLeftIsStart = visualLeftIsStart;
	}
}

/** Visual geometry for a text caret. */
struct TextCaret implements Equatable {
	/** The caret's horizontal position. */
	public final x:Float;

	/** Its baseline's vertical position. */
	public final y:Float;

	/** How far it reaches above the baseline. */
	public final ascender:Float;

	/** How far it reaches below. */
	public final descender:Float;

	/** Its slant, for italic text. */
	public final slope:Float;

	/** The direction of the text at it. */
	public final direction:TextDirection;

	/** A caret's geometry. */
	public function new(x:Float, y:Float, ascender:Float, descender:Float, slope:Float, direction:TextDirection) {
		this.x = x;
		this.y = y;
		this.ascender = ascender;
		this.descender = descender;
		this.slope = slope;
		this.direction = direction;
	}
}

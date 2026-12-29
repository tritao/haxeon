import haxeon.editor.TextDocument.TextDocumentBuffer;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.text.TextDecoration;
import haxeon.ui.widgets.text.TextEditorLayout;

class EditorResizeTests {
	static function near(a:Float, b:Float):Bool return (a - b).abs() < 0.01;

	static function verify(fonts:FontCollection, document:TextDocumentBuffer, layout:TextEditorLayout):Void {
		var fresh = new TextEditorLayout(fonts, document.text, layout.width,
			layout.textStyle, layout.paragraphStyle, document);
		// Unwrapped, a layout shapes paragraph groups as they are needed and its width covers those shaped so far, so
		// the two match once both have shaped every group: a selection over the whole document does that.
		var first = new TextPosition(0, 0), last = new TextPosition(document.codepointCount, 0);
		layout.selectionRects(first, last);
		fresh.selectionRects(first, last);
		var a = layout.measure(), b = fresh.measure();
		if (!near(a.width, b.width) || !near(a.height, b.height))
			throw new Exception('Resize metrics differ from fresh layout at width ${layout.width}: ${a.width} x ${a.height}, fresh ${b.width} x ${b.height}');
		for (offset in [0, 5, (document.codepointCount / 2).toInt(), document.codepointCount]) {
			var actual = layout.caret(new TextPosition(offset, 0));
			var expected = fresh.caret(new TextPosition(offset, 0));
			if (!near(actual.x, expected.x)
				|| !near(actual.y, expected.y)) {
				throw new Exception("Resize caret geometry differs from fresh layout");
			}
		}
		var start = new TextPosition(0, 0), end = new TextPosition(document.codepointCount, 0);
		var actual = layout.selectionRects(start, end, 0, 200), expected = fresh.selectionRects(start, end, 0, 200);
		if (actual.length != expected.length) throw new Exception("Resize selection rectangle count changed");
		for (index in 0...actual.length) {
			var x = actual[index], y = expected[index];
			if (!near(x.x, y.x) || !near(x.y, y.y) || !near(x.width, y.width) || !near(x.height, y.height))
				throw new Exception("Resize selection geometry differs from fresh layout");
		}
		fresh.dispose();
	}

	public static function checkEditorResize():Void {
		var fonts = FontCollection.create();
		fonts.add(TestFiles.TEXT_FONT);
		for (wrap in [TextWrap.None, TextWrap.WordCharacter]) {
			for (alignment in [
				TextAlignment.Start,
				TextAlignment.Center
			]) {
				var document =
					new TextDocumentBuffer([for (i in 0...150) i + " Latin café אבג é long source line"].join("\n"));
				var style = new TextStyle(16), paragraph = new ParagraphStyle(wrap, alignment);
				var layout = new TextEditorLayout(fonts, document.text, 160, style, paragraph, document);
				for (width in [300.0, 75.0, 240.0]) {
					var rowsRevision = layout.visualRowsRevision;
					layout.updateDocument(document, width, style, paragraph);
					if (wrap == TextWrap.None && layout.visualRowsRevision != rowsRevision)
						throw new Exception("Unwrapped viewport resize invalidated visual rows");
					if (wrap != TextWrap.None && layout.visualRowsRevision <= rowsRevision)
						throw new Exception("Wrapped viewport resize did not invalidate visual rows");
					verify(fonts, document, layout);
				}
				var oldLength = document.codepointCount;
				var rowsBeforeEdit = layout.visualRowsRevision;
				document.replace(0, 3, "prefix\n");
				layout.setTextAfterEdit(document, 0, 3, 0, 7, oldLength);
				if (layout.visualRowsRevision <= rowsBeforeEdit)
					throw new Exception("Edit did not invalidate visual rows");
				layout.updateDocument(document, 120, style, paragraph);
				verify(fonts, document, layout);
				document.replace(0, 2, "changed");
				layout.updateDocument(document, 200, style, paragraph);
				verify(fonts, document, layout);
				var revision = layout.geometryRevision;
				layout.updateDocument(document, 200, style, paragraph);
				if (layout.geometryRevision != revision) throw new Exception("Unchanged layout was recomputed");
				layout.dispose();
			}
		}
		fonts.dispose();
	}

	static function mergedSelectionRects(layout:TextEditorLayout, start:Int, end:Int, minY:Float,
			maxY:Float):Array<Rect> {
		var rects:Array<Rect> = [];
		for (rect in layout.selectionRangeRects(new TextPosition(start, 0), new TextPosition(end, 0), minY, maxY))
			rects.push(new Rect(rect.x, rect.y, rect.width, rect.height));
		rects.sort((a, b) -> {
			if (a.y < b.y) return -1;
			if (a.y > b.y) return 1;
			return a.x < b.x ? -1 : a.x > b.x ? 1 : 0;
		});
		var merged:Array<Rect> = [];
		for (rect in rects) {
			if (rect.width <= 0.0 || rect.height <= 0.0)
				continue;
			var previous = merged.length == 0 ? null : merged[merged.length - 1];
			if (previous != null && (previous.y - rect.y).abs() < 0.01
				&& (previous.height - rect.height).abs() < 0.01 && rect.x <= previous.x + previous.width + 0.01) {
				merged[merged.length - 1] = new Rect(previous.x, previous.y,
					(previous.x + previous.width).max(rect.x + rect.width) - previous.x,
					previous.height);
			}
			else {
				merged.push(rect);
			}
		}
		return merged;
	}

	static function checkRectsEqual(actual:Array<Rect>, expected:Array<Rect>, label:String):Void {
		if (actual.length != expected.length)
			throw new Exception('$label: expected ${expected.length} rects, got ${actual.length}');
		for (index in 0...actual.length) {
			var a = actual[index], b = expected[index];
			if (!near(a.x, b.x) || !near(a.y, b.y) || !near(a.width, b.width) || !near(a.height, b.height))
				throw new Exception('$label[$index]: got (${a.x}, ${a.y}, ${a.width}, ${a.height}), expected (${b.x}, ${b.y}, ${b.width}, ${b.height})');
		}
	}

	static function checkEolMarker(rects:Null<Array<Rect>>, layout:TextEditorLayout, offset:Int, label:String):Rect {
		if (rects == null || rects.length != 1)
			throw new Exception('$label: expected 1 EOL marker rect, got ${rects == null ? "null" : "" + rects.length}');
		var marker = rects[0];
		var caret = layout.caret(new TextPosition(offset, 0));
		var caretTop = caret.y + caret.ascender.min(caret.descender);
		if (marker.width <= 0.0 || marker.height <= 0.0 || !near(marker.x, caret.x) || !near(marker.y, caretTop))
			throw new Exception('$label: unexpected EOL marker (${marker.x}, ${marker.y}, ${marker.width}, ${marker.height}) at caret (${caret.x}, $caretTop)');
		return marker;
	}

	@:access(haxeon.ui.widgets.text.TextEditorLayout)
	public static function checkUnderlineRects():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);
		var style = new TextStyle(16);
		var unwrapped = new ParagraphStyle(TextWrap.None, TextAlignment.Start);
		var red = Color.fromBytes(220, 40, 40);

		// Single-line fast path matches merged selectionRangeRects.
		var single = new TextEditorLayout(fonts, "hello world", 400.0, style, unwrapped);
		defer single.dispose();
		var singleFast = single.underlineRects(2, 7, -1.0e30, 1.0e30);
		if (singleFast == null) throw new Exception("Single-line underlineRects unexpectedly fell back to null");
		var singleExpected = mergedSelectionRects(single, 2, 7, -1.0e30, 1.0e30);
		checkRectsEqual(singleFast, singleExpected, "single-line fast path");
		var singleDec = new TextDecoration(2, 7, red, WavyUnderline).rectangles(single, -1.0e30, 1.0e30);
		checkRectsEqual(singleDec, singleExpected, "single-line decoration");

		// Multi-line fast path and interior EOL '\n'.
		var multi = new TextEditorLayout(fonts, "alpha\nbeta\ngamma", 400.0, style, unwrapped);
		defer multi.dispose();
		var multiFast = multi.underlineRects(3, 13, -1.0e30, 1.0e30);
		if (multiFast == null) throw new Exception("Multi-line underlineRects unexpectedly fell back to null");
		var multiExpected = [
			mergedSelectionRects(multi, 3, 5, -1.0e30, 1.0e30)[0],
			mergedSelectionRects(multi, 6, 10, -1.0e30, 1.0e30)[0],
			mergedSelectionRects(multi, 11, 13, -1.0e30, 1.0e30)[0]
		];
		checkRectsEqual(multiFast, multiExpected, "multi-line fast path");
		checkEolMarker(multi.underlineRects(5, 6, -1.0e30, 1.0e30), multi, 5, "interior EOL");

		// EOF trailing '\n'.
		var eof = new TextEditorLayout(fonts, "alpha\n", 400.0, style, unwrapped);
		defer eof.dispose();
		checkEolMarker(eof.underlineRects(5, 6, -1.0e30, 1.0e30), eof, 5, "EOF trailing LF");
		var eofWhole = eof.underlineRects(0, 6, -1.0e30, 1.0e30);
		if (eofWhole == null) throw new Exception("EOF trailing LF whole-line underlineRects returned null");
		checkRectsEqual(eofWhole, mergedSelectionRects(eof, 0, 5, -1.0e30, 1.0e30), "EOF trailing LF whole line");

		// Line-64 chunk boundary EOL '\n' and cross-boundary range.
		var lines = [for (i in 0...70) "line" + i];
		var doc = new TextDocumentBuffer(lines.join("\n"));
		var chunked = new TextEditorLayout(fonts, doc.text, 400.0, style, unwrapped, doc);
		defer chunked.dispose();
		// Shape every chunk so underlineRects exercises its fast path across chunk 0 and chunk 1.
		chunked.selectionRects(new TextPosition(0, 0), new TextPosition(doc.codepointCount, 0));
		var r63 = doc.paragraphRangeAtIndex(63);
		var r64 = doc.paragraphRangeAtIndex(64);
		checkEolMarker(chunked.underlineRects(r63.end, r63.end + 1, -1.0e30, 1.0e30), chunked, r63.end,
			"line-64 chunk boundary EOL");
		var across = chunked.underlineRects(r63.start, r64.end, -1.0e30, 1.0e30);
		if (across == null) throw new Exception("Cross-chunk underlineRects returned null");
		checkRectsEqual(across, [
			mergedSelectionRects(chunked, r63.start, r63.end, -1.0e30, 1.0e30)[0],
			mergedSelectionRects(chunked, r64.start, r64.end, -1.0e30, 1.0e30)[0]
		], "cross-chunk underline");

		// Empty line 63 at the chunk boundary: EOL '\n' must land on empty line 63, below line 62.
		var emptyBoundaryLines = [for (i in 0...70) i == 63 ? "" : "line" + i];
		var emptyDoc = new TextDocumentBuffer(emptyBoundaryLines.join("\n"));
		var emptyChunked = new TextEditorLayout(fonts, emptyDoc.text, 400.0, style, unwrapped, emptyDoc);
		defer emptyChunked.dispose();
		emptyChunked.selectionRects(new TextPosition(0, 0), new TextPosition(emptyDoc.codepointCount, 0));
		var empty63 = emptyDoc.paragraphRangeAtIndex(63);
		var line62Caret = emptyChunked.caret(new TextPosition(emptyDoc.paragraphRangeAtIndex(62).start, 0));
		var empty63Marker = checkEolMarker(emptyChunked.underlineRects(empty63.end, empty63.end + 1, -1.0e30, 1.0e30),
			emptyChunked, empty63.end, "empty line-64 boundary EOL");
		if (empty63Marker.y <= line62Caret.y)
			throw new Exception("Empty line-64 boundary EOL marker landed on line 62 instead of line 63");

		// CRLF: interior, EOF, and chunk-boundary.
		var crlf = new TextEditorLayout(fonts, "alpha\r\nbeta\r\n", 400.0, style, unwrapped);
		defer crlf.dispose();
		checkEolMarker(crlf.underlineRects(5, 7, -1.0e30, 1.0e30), crlf, 5, "interior CRLF");
		checkEolMarker(crlf.underlineRects(11, 13, -1.0e30, 1.0e30), crlf, 11, "EOF CRLF");
		var crlfText = crlf.underlineRects(0, 7, -1.0e30, 1.0e30);
		if (crlfText == null) throw new Exception("CRLF text underlineRects returned null");
		checkRectsEqual(crlfText, mergedSelectionRects(crlf, 0, 5, -1.0e30, 1.0e30), "CRLF text line");
		var crlfDoc = new TextDocumentBuffer(lines.join("\r\n"));
		var crlfChunked = new TextEditorLayout(fonts, crlfDoc.text, 400.0, style, unwrapped, crlfDoc);
		defer crlfChunked.dispose();
		crlfChunked.selectionRects(new TextPosition(0, 0), new TextPosition(crlfDoc.codepointCount, 0));
		var crlf63 = crlfDoc.paragraphRangeAtIndex(63);
		checkEolMarker(crlfChunked.underlineRects(crlf63.end - 1, crlf63.end + 1, -1.0e30, 1.0e30), crlfChunked,
			crlf63.end - 1, "chunk-boundary CRLF");
		var crlf63Full = crlfChunked.underlineRects(crlf63.start, crlf63.end, -1.0e30, 1.0e30);
		if (crlf63Full == null) throw new Exception("Chunk-boundary CRLF full-line underlineRects returned null");
		checkRectsEqual(crlf63Full, mergedSelectionRects(crlfChunked, crlf63.start, crlf63.end - 1, -1.0e30, 1.0e30),
			"chunk-boundary CRLF full line ending at CR");
		var crlf63Slice = crlfChunked.underlineRects(crlf63.start + 2, crlf63.end, -1.0e30, 1.0e30);
		if (crlf63Slice == null) throw new Exception("Chunk-boundary CRLF slice underlineRects returned null");
		checkRectsEqual(crlf63Slice,
			mergedSelectionRects(crlfChunked, crlf63.start + 2, crlf63.end - 1, -1.0e30, 1.0e30),
			"chunk-boundary CRLF slice ending at CR");
		checkEolMarker(crlfChunked.underlineRects(crlf63.end - 1, crlf63.end, -1.0e30, 1.0e30), crlfChunked,
			crlf63.end - 1, "chunk-boundary CRLF CR-only");
		checkEolMarker(crlfChunked.underlineRects(crlf63.end, crlf63.end + 1, -1.0e30, 1.0e30), crlfChunked,
			crlf63.end - 1, "chunk-boundary CRLF LF-only");

		// RTL paragraph direction and RTL content fall back to selectionRangeRects.
		var rtlStyle = new ParagraphStyle(TextWrap.None, TextAlignment.Start, null, TextDirection.Rtl);
		var rtlForced = new TextEditorLayout(fonts, "hello", 400.0, style, rtlStyle);
		defer rtlForced.dispose();
		if (rtlForced.underlineRects(0, 5, -1.0e30, 1.0e30) != null)
			throw new Exception("Explicit RTL paragraph did not fall back to selectionRangeRects");
		checkRectsEqual(new TextDecoration(0, 5, red, Underline).rectangles(rtlForced, -1.0e30, 1.0e30),
			mergedSelectionRects(rtlForced, 0, 5, -1.0e30, 1.0e30), "explicit RTL fallback");
		var rtlText = new TextEditorLayout(fonts, "שלום", 400.0, style, unwrapped);
		defer rtlText.dispose();
		if (rtlText.underlineRects(0, 4, -1.0e30, 1.0e30) != null)
			throw new Exception("RTL text did not fall back to selectionRangeRects");
		checkRectsEqual(new TextDecoration(0, 4, red, Underline).rectangles(rtlText, -1.0e30, 1.0e30),
			mergedSelectionRects(rtlText, 0, 4, -1.0e30, 1.0e30), "RTL content fallback");

		// Wrapped text falls back to selectionRangeRects with exact parity.
		var wrappedStyle = new ParagraphStyle(TextWrap.WordCharacter, TextAlignment.Start);
		var wrappedText = "one two three four five six";
		var wrapped = new TextEditorLayout(fonts, wrappedText, 60.0, style, wrappedStyle);
		defer wrapped.dispose();
		if (wrapped.underlineRects(0, wrappedText.codePointCount(), -1.0e30, 1.0e30) != null)
			throw new Exception("Wrapped text did not fall back to selectionRangeRects");
		var wrappedActual = new TextDecoration(0, wrappedText.codePointCount(), red, WavyUnderline).rectangles(wrapped,
			-1.0e30,
			1.0e30);
		var wrappedExpected = mergedSelectionRects(wrapped, 0, wrappedText.codePointCount(), -1.0e30, 1.0e30);
		if (wrappedActual.length < 2)
			throw new Exception("Wrapped text test fixture did not wrap into multiple rows");
		checkRectsEqual(wrappedActual, wrappedExpected, "wrapped fallback parity");
	}
}

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
@:test function editorResize():Void
	EditorResizeTests.checkEditorResize();

@:test function editorUnderlineRects():Void
	EditorResizeTests.checkUnderlineRects();
#end

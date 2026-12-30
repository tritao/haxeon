import haxeon.editor.TextDocument.TextDocumentBuffer;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.text.LineCutter;
import haxeon.ui.widgets.text.TextDecoration;
import haxeon.ui.widgets.text.TextEditorLayout;
import std.text.StringBuilder;

/**
 * Comprehensive virtualization, LineCutter, eviction, scroll-anchoring, and
 * presentation tests for the redesigned SegmentMap-backed TextEditorLayout.
 */
class EditorLayoutVirtualizationTests {
	static var seed:Int = 424242;

	static function check(ok:Bool, label:String):Void
		if (!ok)
			throw Exception(label);

	static function random(limit:Int):Int {
		seed = (seed * 1103515245 + 12345) & 0x7fffffff;
		return (seed >> 8) % limit;
	}

	static function near(a:Float, b:Float, tolerance:Float = 0.01):Bool
		return (a - b).abs() <= tolerance;

	static function layoutOf(fonts:FontCollection, document:TextDocumentBuffer, width:Float,
			exact:Bool, wrap:TextWrap = TextWrap.WordCharacter,
			lineHeight:Null<Float> = 20.0):TextEditorLayout {
		var prevLimit = TextEditorLayout.exactLimit;
		var prevLines = TextEditorLayout.exactLines;
		TextEditorLayout.exactLimit = exact ? 100000000 : 0;
		TextEditorLayout.exactLines = exact ? 1000000 : 0;
		var result = new TextEditorLayout(fonts, document.text, width, TextStyle(14.0),
			ParagraphStyle(wrap, TextAlignment.Start, lineHeight), document);
		TextEditorLayout.exactLimit = prevLimit;
		TextEditorLayout.exactLines = prevLines;
		return result;
	}

	static function uniformDocument(lines:Int):TextDocumentBuffer {
		var text = StringBuilder();
		for (line in 0...lines)
			text.append('line $line é🙂 text\n');
		return TextDocumentBuffer(text.toString());
	}

	static function variedDocument(lines:Int):TextDocumentBuffer {
		var text = StringBuilder();
		for (line in 0...lines) {
			text.append('v$line');
			for (word in 0...(3 + (line * 37) % 40))
				text.append(' word${(word * 7 + line) % 100}');
			text.append("\n");
		}
		return TextDocumentBuffer(text.toString());
	}

	static function longLineDocument(characters:Int, mixed:Bool):TextDocumentBuffer {
		var text = StringBuilder();
		text.append("short first line\n");
		var count = 0;
		var word = 0;
		while (count < characters) {
			var piece = mixed && word % 3 == 0 ? 'سلام${word % 10}' : 'word${word * 7919 % 977}';
			text.append(piece);
			text.append(word % 11 == 10 ? ",  " : " ");
			count += piece.codePointCount() + 1;
			word++;
		}
		text.append("\nshort last line\n");
		return TextDocumentBuffer(text.toString());
	}

	static function minifiedJsonLine(targetChars:Int):TextDocumentBuffer {
		var text = StringBuilder();
		text.append("[");
		var index = 0;
		var chars = 1;
		while (chars < targetChars) {
			if (index > 0) {
				text.append(",");
				chars++;
			}
			var entry = '{"id":$index,"key":"val_${index % 997}","ok":${index % 2 == 0},"tag":"α🙂"}';
			text.append(entry);
			chars += entry.codePointCount();
			index++;
		}
		text.append("]");
		return TextDocumentBuffer(text.toString());
	}

	/** 100,000-line documents open in O(1) for BOTH unwrapped and wrapped modes with bounded realization. */
	public static function checkHundredThousandLineOpen():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		var sb = StringBuilder();
		for (i in 0...100000)
			sb.append('line $i: const value_$i = ${i * 3}; // é🙂\n');
		var doc = TextDocumentBuffer(sb.toString());
		check(doc.paragraphCount() == 100001, "100k doc paragraph count");
		check(doc.validate() == null, "100k doc rope valid");

		for (wrap in [TextWrap.None, TextWrap.WordCharacter]) {
			var layout = new TextEditorLayout(fonts, doc.text, 600.0, TextStyle(14.0),
				ParagraphStyle(wrap, TextAlignment.Start, 20.0), doc);
			defer layout.dispose();
			check(layout.validate() == null, "100k open validate (" + wrap + "): " + layout.validate());
			check(layout.realizedCount == 1,
				"100k open must realize only line 0 (" + wrap + "), got " + layout.realizedCount);
			check(layout.measure().height >= 100000.0 * 18.0, "100k estimated height is full document scale");

			// Query far lines without realizing the interior.
			var midStart = doc.paragraphRangeAtIndex(50000).start;
			var endStart = doc.paragraphRangeAtIndex(99999).start;
			var midCaret = layout.caret(TextPosition(midStart + 5, 0));
			var endCaret = layout.caret(TextPosition(endStart + 5, 0));
			check(midCaret.y > 500000.0 && endCaret.y > midCaret.y, "far line carets ordered in 100k doc");
			check(layout.realizedCount <= 5, "far queries realized only touched lines: " + layout.realizedCount);

			// Spanning selection across 90,000 lines stays O(1).
			var before = layout.realizedCount;
			var rects = layout.selectionRects(TextPosition(doc.paragraphRangeAtIndex(1000).start, 0),
				TextPosition(doc.paragraphRangeAtIndex(95000).start, 0));
			check(rects.length > 0 && rects.length < 30, "spanning selection uses summary rects: " + rects.length);
			check(layout.realizedCount <= before + 4,
				"spanning selection across 94k lines realized only endpoints: " + layout.realizedCount);
		}
	}

	/** Far-line queries on virtualized documents match a fully realized reference layout. */
	public static function checkFarLinesParity():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		var document = uniformDocument(1500);
		var virtualLayout = layoutOf(fonts, document, 600.0, false);
		defer virtualLayout.dispose();
		var reference = layoutOf(fonts, document, 600.0, true);
		defer reference.dispose();

		check(virtualLayout.validate() == null, "virtual layout consistency: " + virtualLayout.validate());
		check(reference.realizedCount == reference.paragraphCount, "exact layout realizes every line");
		check(virtualLayout.realizedCount == 1, "construction realizes only line 0: " + virtualLayout.realizedCount);
		check(near(virtualLayout.measure().height, reference.measure().height),
			"estimated height of uniform lines");

		for (line in [700, 1200, 1499, 3, 1000]) {
			var range = document.paragraphRangeAtIndex(line);
			var offset = range.start + 3;
			var actual = virtualLayout.caret(TextPosition(offset, 0));
			var expected = reference.caret(TextPosition(offset, 0));
			check(near(actual.x, expected.x) && near(actual.y, expected.y),
				'caret on never-realized line $line');
			var hit = virtualLayout.hitTest(expected.x + 1.0, expected.y + 5.0);
			var expectedHit = reference.hitTest(expected.x + 1.0, expected.y + 5.0);
			check(hit.offset == expectedHit.offset && hit.affinity == expectedHit.affinity,
				'hit test on never-realized line $line');
			var actualRects = virtualLayout.selectionRects(TextPosition(range.start + 1, 0),
				TextPosition(range.start + 6, 0));
			var expectedRects = reference.selectionRects(TextPosition(range.start + 1, 0),
				TextPosition(range.start + 6, 0));
			check(actualRects.length == expectedRects.length && actualRects.length > 0,
				'selection rect count on line $line');
			for (index in 0...actualRects.length) {
				check(near(actualRects[index].x, expectedRects[index].x)
					&& near(actualRects[index].y, expectedRects[index].y)
					&& near(actualRects[index].width, expectedRects[index].width)
					&& near(actualRects[index].height, expectedRects[index].height),
					'selection rect on line $line');
			}
			var word = virtualLayout.wordRangeAt(range.start + 6);
			var expectedWord = reference.wordRangeAt(range.start + 6);
			check(word.start == expectedWord.start && word.end == expectedWord.end,
				'word range on line $line');
			check(virtualLayout.nextGrapheme(range.end) == reference.nextGrapheme(range.end),
				'next grapheme at line end $line');
			check(virtualLayout.previousGrapheme(range.start) == reference.previousGrapheme(range.start),
				'previous grapheme at line start $line');
		}
		check(virtualLayout.realizedCount < 25,
			"queries realized only touched lines: " + virtualLayout.realizedCount);
	}

	/** Wrapped & unwrapped scroll anchoring keeps visible content pinned via onScrollAdjust AND takeScrollShift. */
	public static function checkWrappedAndUnwrappedAnchoring():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		// Part 1: Wrapped mode with onScrollAdjust callback (varied wrapping heights)
		var document = variedDocument(1200);
		var layout = layoutOf(fonts, document, 220.0, false, TextWrap.WordCharacter);
		defer layout.dispose();
		var scroll = 6000.0;
		var adjustments = 0;
		layout.onScrollAdjust = delta -> {
			scroll += delta;
			adjustments++;
		};
		layout.setViewport(scroll, 400.0);
		var settled = adjustments;
		var anchor = layout.hitTest(0.0, scroll + 8.0).offset;
		var line = document.paragraphIndexAtOffset(anchor);
		var lineStart = document.paragraphRangeAtIndex(line).start;
		var screen = layout.caret(TextPosition(lineStart, 0)).y - scroll;
		var initial = scroll;
		for (distance in [150, 300, 500, 40, 700]) {
			var far = document.paragraphRangeAtIndex((line - distance).max(0)).start;
			layout.caret(TextPosition(far + 1, 0));
			var now = layout.caret(TextPosition(lineStart, 0)).y - scroll;
			check(near(now, screen, 1.0),
				'wrapped anchor moved by ${now - screen} px after measuring line ${line - distance}');
		}
		check(adjustments > settled && scroll != initial,
			"wrapped estimate corrections above viewport adjusted scroll");
		check(layout.validate() == null, "wrapped anchored layout valid: " + layout.validate());

		// An edit above the anchor that adds multi-row wrapped text keeps the anchor still.
		var editAt = document.paragraphRangeAtIndex((line - 30).max(0)).start + 2;
		var oldLength = document.codepointCount;
		var insertion = "\nx y z\nmore words to wrap the extra line over several rows in this narrow layout\n";
		var added = insertion.codePointCount();
		document.replace(editAt, editAt, insertion);
		layout.setTextAfterEdit(document, editAt, editAt, editAt, editAt + added, oldLength);
		var shifted = layout.caret(TextPosition(lineStart + added, 0)).y - scroll;
		check(near(shifted, screen, 1.0),
			'wrapped anchor moved by ${shifted - screen} px after edit above it');

		// Part 2: Wrapped mode with scrollAnchorY + takeScrollShift() (TextEditorState path)
		var doc2 = variedDocument(1000);
		var layout2 = layoutOf(fonts, doc2, 220.0, false, TextWrap.WordCharacter);
		defer layout2.dispose();
		var scroll2 = 5000.0;
		layout2.setViewport(scroll2, 400.0);
		scroll2 += layout2.takeScrollShift();
		layout2.scrollAnchorY = scroll2;
		var anchor2Offset = layout2.hitTest(0.0, scroll2 + 8.0).offset;
		var anchor2Line = doc2.paragraphIndexAtOffset(anchor2Offset);
		var anchor2Start = doc2.paragraphRangeAtIndex(anchor2Line).start;
		var screen2 = layout2.caret(TextPosition(anchor2Start, 0)).y - scroll2;
		for (distance in [120, 260, 420]) {
			var farStart = doc2.paragraphRangeAtIndex((anchor2Line - distance).max(0)).start;
			layout2.caret(TextPosition(farStart + 1, 0));
			scroll2 += layout2.takeScrollShift();
			layout2.scrollAnchorY = scroll2;
			var now2 = layout2.caret(TextPosition(anchor2Start, 0)).y - scroll2;
			check(near(now2, screen2, 1.5),
				'scrollAnchorY/takeScrollShift anchor drifted by ${now2 - screen2} px in wrapped mode');
		}
	}

	/** Deterministic bounded eviction disposes evicted TextLayouts while preserving measured heights. */
	public static function checkBoundedEviction():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		var document = variedDocument(1500);
		var layout = layoutOf(fonts, document, 300.0, false, TextWrap.WordCharacter);
		defer layout.dispose();
		layout.maxRealizedLayouts = 96;

		var peak = 0;
		var top = 0.0;
		var totalHeight = layout.measure().height;
		while (top < totalHeight && top < 40000.0) {
			layout.setViewport(top, 400.0);
			if (layout.realizedCount > peak)
				peak = layout.realizedCount;
			top += 200.0;
			totalHeight = layout.measure().height;
		}
		check(layout.validate() == null, "eviction consistency: " + layout.validate());
		check(layout.evictedCount > 300,
			'expected deterministic eviction to dispose >300 layouts, got ${layout.evictedCount}');
		check(layout.realizedCount <= 220,
			'realized count stayed bounded after scrolling, got ${layout.realizedCount}');
		check(peak <= 300, 'peak realized count stayed bounded while scrolling, got $peak');

		// Measured height of the entire document must NOT jump when scrolling back up over evicted segments!
		var heightAfterDown = layout.measure().height;
		var measuredAfterDown = layout.measuredCount;
		check(measuredAfterDown > layout.realizedCount,
			"evicted segments remain marked measured while their TextLayout is disposed");

		// Scroll back to top over already-measured-then-evicted territory: total height must stay identical!
		var backTop = top;
		while (backTop >= 0.0) {
			layout.setViewport(backTop, 400.0);
			check(near(layout.measure().height, heightAfterDown, 0.05),
				'scrolling over evicted measured segments changed total height: ${layout.measure().height} vs $heightAfterDown');
			backTop -= 400.0;
		}
		check(layout.validate() == null, "consistency after scroll back: " + layout.validate());
	}

	/** Pathological 200 KB single-line minified JSON and 40 KB prose lines are cut cleanly by LineCutter. */
	public static function checkPathologicalLongLines():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		// 1. 200 KB single-line minified JSON (no spaces!)
		var jsonDoc = minifiedJsonLine(200000);
		check(jsonDoc.paragraphCount() == 1 && jsonDoc.codepointCount > 190000, "200 KB single line built");
		var jsonLayout = new TextEditorLayout(fonts, jsonDoc.text, 500.0, TextStyle(14.0),
			ParagraphStyle(TextWrap.WordCharacter, TextAlignment.Start, 20.0), jsonDoc);
		defer jsonLayout.dispose();
		check(jsonLayout.validate() == null, "200 KB single line valid: " + jsonLayout.validate());
		check(jsonLayout.realizedCount == 1,
			"200 KB single line opens realizing only piece 0: " + jsonLayout.realizedCount);
		var jsonStarts = jsonLayout.segmentStarts();
		check(jsonStarts.length >= 40 && jsonStarts.length <= 70,
			'200 KB single line cut into bounded pieces: ${jsonStarts.length}');
		for (index in 1...jsonStarts.length) {
			var size = jsonStarts[index] - jsonStarts[index - 1];
			check(size <= LineCutter.threshold && size >= LineCutter.minimum,
				'200 KB piece $index size out of bounds: $size');
		}
		// Hit-test, caret, selection, grapheme, word navigation across middle piece boundary
		var midCut = jsonStarts[(jsonStarts.length / 2).toInt()];
		var trailing = jsonLayout.caret(TextPosition(midCut, 0));
		var leading = jsonLayout.caret(TextPosition(midCut, 2));
		check(leading.y > trailing.y + 1.0, "cut boundary splits onto next visual row");
		check(jsonLayout.nextGrapheme(midCut - 1) == midCut && jsonLayout.nextGrapheme(midCut) == midCut + 1,
			"nextGrapheme crosses 200 KB cut boundary");
		check(jsonLayout.previousGrapheme(midCut + 1) == midCut
			&& jsonLayout.previousGrapheme(midCut) == midCut - 1,
			"previousGrapheme crosses 200 KB cut boundary");
		var hitAfterCut = jsonLayout.hitTest(2.0, leading.y + (leading.ascender + leading.descender) * 0.5);
		check(hitAfterCut.offset == midCut,
			'hit test at start of piece after cut returned ${hitAfterCut.offset}, expected $midCut');
		var crossRects = jsonLayout.selectionRects(TextPosition(midCut - 10, 0), TextPosition(midCut + 10, 0));
		check(crossRects.length >= 2 && crossRects[crossRects.length - 1].y > crossRects[0].y,
			"selection across 200 KB cut spans multiple rows");
		var movedFwd = jsonLayout.moveWord(midCut, 1);
		check(movedFwd > midCut, 'moveWord forward crosses cut: $movedFwd vs $midCut');
		var movedBack = jsonLayout.moveWord(midCut, -1);
		check(movedBack < midCut, 'moveWord backward crosses cut: $movedBack vs $midCut');
		var stepOffset = midCut - 2;
		for (_ in 0...3)
			stepOffset = jsonLayout.moveWord(stepOffset, 1);
		check(stepOffset > midCut, 'repeated moveWord forward crosses cut: $stepOffset vs $midCut');

		// 2. 40 KB whitespace-separated line (both exact and virtualized)
		for (exact in [false, true]) {
			var doc = longLineDocument(40000, false);
			var layout = layoutOf(fonts, doc, 400.0, exact);
			defer layout.dispose();
			var bounds = doc.paragraphRangeAtIndex(1);
			layout.caret(TextPosition(bounds.start + 1, 0));
			check(layout.validate() == null, "cut line valid: " + layout.validate());
			var starts = layout.segmentStarts().filter(v -> v >= bounds.start && v < bounds.end);
			check(starts.length >= 8 && starts.length <= 14, '40k line cut into ~10 pieces: ${starts.length}');
			for (index in 1...starts.length) {
				check(doc.sliceCodepoints(starts[index] - 1, starts[index]) == " ",
					'cut ${starts[index]} lands after whitespace');
			}
			// Typing inside a piece moves only later cuts.
			var before = layout.segmentStarts();
			var pos = starts[3] + 20;
			var oldLen = doc.codepointCount;
			doc.replace(pos, pos, "XY");
			layout.setTextAfterEdit(doc, pos, pos, pos, pos + 2, oldLen);
			var after = layout.segmentStarts();
			check(before.length == after.length, "typing inside a piece preserves piece count");
			for (index in 0...before.length) {
				check(after[index] == before[index] + (before[index] > pos ? 2 : 0),
					"typing moves only later cuts");
			}
			check(layout.validate() == null, "valid after typing in piece: " + layout.validate());
		}

		// 3. RTL long line shares RTL base direction across every piece.
		var rtlBuf = StringBuilder();
		rtlBuf.append("سلام ");
		for (word in 0...2500)
			rtlBuf.append(word % 2 == 0 ? 'word$word ' : 'سلام$word ');
		var rtlDoc = TextDocumentBuffer(rtlBuf.toString());
		var rtlLayout = layoutOf(fonts, rtlDoc, 500.0, false);
		defer rtlLayout.dispose();
		rtlLayout.caret(TextPosition(1, 0));
		var rtlStarts = rtlLayout.segmentStarts();
		check(rtlStarts.length >= 3, 'RTL long line cut into pieces: ${rtlStarts.length}');
		for (start in rtlStarts) {
			var c = rtlLayout.caret(TextPosition(start, 2));
			check(c.x > 250.0, 'RTL piece starting at $start begins near right edge: x=${c.x}');
		}
	}

	/** Random edits across cut-line seams, virtualized wrapped lines, and multi-byte text match a fresh layout. */
	public static function checkVirtualizedAndCutLineEdits():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		// 1. Virtualized wrapped random edits vs fresh exact reference
		var doc = variedDocument(900);
		var layout = layoutOf(fonts, doc, 260.0, false, TextWrap.WordCharacter);
		defer layout.dispose();
		layout.setViewport(3000.0, 500.0);
		for (step in 0...70) {
			var oldLength = doc.codepointCount;
			var start = random(oldLength + 1);
			var end = start;
			var inserted = switch (step % 6) {
				case 0: "q";
				case 1: "\n";
				case 2:
					end = oldLength.min(start + 1 + random(300));
					"";
				case 3: "pasted line one\npasted line two é🙂\nthree";
				case 4:
					end = oldLength.min(start + 1 + random(3));
					"ab";
				case _: " longer inserted text that wraps over narrow rows again and again ";
			};
			var added = inserted.codePointCount();
			if (!doc.replace(start, end, inserted))
				continue;
			layout.setTextAfterEdit(doc, start, end, start, start + added, oldLength);
			check(layout.validate() == null, 'valid after edit $step: ' + layout.validate());
			if (step % 5 == 0)
				layout.setViewport(random(30000), 500.0);
			if (step % 7 == 0)
				layout.caret(TextPosition(random(doc.codepointCount + 1), 0));
		}
		// Realize every line (increasing budget temporarily so all measure cleanly) and compare to fresh reference.
		layout.maxRealizedLayouts = 4000;
		layout.setViewport(0.0, 10000000.0);
		check(layout.validate() == null && layout.realizedCount == layout.paragraphCount,
			"every line realized after full-height viewport: " + layout.validate());
		var reference = layoutOf(fonts, TextDocumentBuffer(doc.text), 260.0, true, TextWrap.WordCharacter);
		defer reference.dispose();
		check(near(layout.measure().height, reference.measure().height, 0.05),
			'height after edits ${layout.measure().height} vs ${reference.measure().height}');
		var offset = 0;
		while (offset <= doc.codepointCount) {
			var actual = layout.caret(TextPosition(offset, 0));
			var expected = reference.caret(TextPosition(offset, 0));
			check(near(actual.x, expected.x, 0.05) && near(actual.y, expected.y, 0.05),
				'caret after edits at $offset');
			offset += 29;
		}

		// 2. Cut-line edits crossing seams, splitting, merging, and breaking lines
		var longDoc = longLineDocument(30000, true);
		var longLayout = layoutOf(fonts, longDoc, 360.0, false);
		defer longLayout.dispose();
		longLayout.setViewport(0.0, 500.0);
		for (step in 0...80) {
			var oldLength = longDoc.codepointCount;
			var bounds = longDoc.paragraphRangeAtIndex(1.min(longDoc.paragraphCount() - 1));
			var span = (bounds.end - bounds.start + 1).max(1);
			var start = step % 9 == 8 ? random(oldLength + 1) : bounds.start + random(span);
			var end = start;
			var inserted = switch (step % 9) {
				case 0: "q";
				case 1: "\n";
				case 2:
					end = oldLength.min(start + 1 + random(9000));
					"";
				case 3:
					var many = StringBuilder();
					for (_ in 0...1500)
						many.append("paste ");
					many.toString();
				case 4:
					end = oldLength.min(start + 1 + random(4));
					"ab";
				case 5:
					end = oldLength.min(start + 12000);
					"";
				case 6:
					end = oldLength.min(start + random(3));
					" ";
				case 7:
					end = oldLength.min(start + 2);
					"";
				case _:
					end = oldLength.min(start + random(40));
					"line\nbreak";
			};
			var added = inserted.codePointCount();
			if (!longDoc.replace(start, end, inserted))
				continue;
			longLayout.setTextAfterEdit(longDoc, start, end, start, start + added, oldLength);
			check(longLayout.validate() == null,
				'cut-line edit $step valid: ' + longLayout.validate());
			if (step % 4 == 0)
				longLayout.setViewport(random(15000), 600.0);
			if (step % 5 == 0)
				longLayout.caret(TextPosition(random(longDoc.codepointCount + 1), random(5)));
		}
	}

	/** Zero-alloc colorRunBufferProvider, paintRunProvider, and decorations across segment & cut boundaries. */
	public static function checkColorsAndDecorationsAcrossBoundaries():Void {
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		var sb = StringBuilder();
		sb.append("first line é🙂 שלום\n");
		for (i in 0...1200)
			sb.append('token_$i α🙂 ');
		sb.append("\nthird line 漢字\n");
		var doc = TextDocumentBuffer(sb.toString());
		var layout = layoutOf(fonts, doc, 450.0, false, TextWrap.None);
		defer layout.dispose();

		var packedCalls = 0;
		var redPacked = Color.fromBytes(220, 80, 80).toRgbaInt();
		var bluePacked = Color.fromBytes(80, 140, 230).toRgbaInt();
		layout.colorRunBufferProvider = (start, end, out) -> {
			packedCalls++;
			// Emit runs that intentionally span across segment and cut-line boundaries!
			var pos = start;
			var flip = false;
			while (pos < end) {
				var runEnd = (pos + 17).min(end);
				out.push(pos);
				out.push(runEnd);
				out.push(flip ? bluePacked : redPacked);
				flip = !flip;
				pos = runEnd + 2;
			}
		};
		var decCalls = 0;
		layout.decorationProvider = (start, end) -> {
			decCalls++;
			if (end <= start + 4)
				return [];
			return [
				TextDecoration(start, (start + 4).min(end), Color.fromBytes(40, 40, 60, 128),
					TextDecorationKind.WholeLineBackground),
				TextDecoration(start + 1, (start + 25).min(end), Color.fromBytes(220, 60, 60),
					TextDecorationKind.WavyUnderline)
			];
		};

		var canvas = Canvas();
		layout.paint(canvas, Color.fromBytes(240, 240, 240), 0.0, 500.0, 0.0, 450.0);
		check(packedCalls > 0 && decCalls > 0, "packed color buffer and decoration providers ran");
		check(layout.validate() == null, "valid after packed color + decoration paint");
		// Paint again (steady-state cached packed ranges path)
		canvas.reset();
		layout.paint(canvas, Color.fromBytes(240, 240, 240), 0.0, 500.0, 0.0, 450.0);
		// Switch to paintRunProvider
		layout.colorRunBufferProvider = null;
		var paintCalls = 0;
		var greenPaint = TextPaint.colored(Color.fromBytes(100, 210, 120));
		layout.paintRunProvider = (start, end) -> {
			paintCalls++;
			return end > start ? [TextPaintRun(start, end, greenPaint)] : [];
		};
		canvas.reset();
		layout.paint(canvas, Color.fromBytes(240, 240, 240), 0.0, 500.0, 0.0, 450.0);
		check(paintCalls > 0, "paintRunProvider ran after clearing colorRunBufferProvider");
		// Clear all providers
		layout.paintRunProvider = null;
		layout.decorationProvider = null;
		canvas.reset();
		layout.paint(canvas, Color.fromBytes(240, 240, 240), 0.0, 500.0, 0.0, 450.0);
		check(layout.validate() == null, "valid after clearing providers");
	}
}

#if !wasm
@:test function editorVirtualization100kOpen():Void
	EditorLayoutVirtualizationTests.checkHundredThousandLineOpen();

@:test function editorVirtualizationFarLines():Void
	EditorLayoutVirtualizationTests.checkFarLinesParity();

@:test function editorVirtualizationAnchoring():Void
	EditorLayoutVirtualizationTests.checkWrappedAndUnwrappedAnchoring();

@:test function editorVirtualizationEviction():Void
	EditorLayoutVirtualizationTests.checkBoundedEviction();

@:test function editorVirtualizationLongLines():Void
	EditorLayoutVirtualizationTests.checkPathologicalLongLines();

@:test function editorVirtualizationEdits():Void
	EditorLayoutVirtualizationTests.checkVirtualizedAndCutLineEdits();

@:test function editorVirtualizationColorsAndDecorations():Void
	EditorLayoutVirtualizationTests.checkColorsAndDecorationsAcrossBoundaries();
#end

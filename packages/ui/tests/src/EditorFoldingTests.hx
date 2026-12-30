import haxeon.editor.TextDocument.TextDocumentBuffer;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.text.TextDecoration.TextFoldRange;
import haxeon.ui.widgets.text.TextEditorFolding;
import haxeon.ui.widgets.text.TextEditorLayout;
import haxeon.ui.widgets.text.TextEditorState;
import std.text.StringBuilder;

/** Unit tests for visual code folding in `TextEditorFolding`, `TextEditorLayout`, and `TextEditorState`. */
class EditorFoldingTests {
	static function check(ok:Bool, label:String):Void
		if (!ok)
			throw Exception(label);

	static function near(a:Float, b:Float, tolerance:Float = 0.05):Bool
		return (a - b).abs() <= tolerance;

	static function sampleDocument(lines:Int):TextDocumentBuffer {
		final sb = StringBuilder();
		for (i in 0...lines) {
			if (i > 0)
				sb.append("\n");
			sb.append('line $i content');
		}
		return TextDocumentBuffer(sb.toString());
	}

	/** Verifies range sorting, clamping, nested subsumption, overlap merge, and adjacent preservation. */
	public static function checkNormalization():Void {
		// Invalid and out-of-range entries are dropped; endLine is clamped.
		final r1 = TextEditorFolding.normalize([
			TextFoldRange(-2, 5),
			TextFoldRange(3, 3),
			TextFoldRange(5, 2),
			TextFoldRange(10, 15),
			TextFoldRange(6, 99)
		], 9);
		check(r1.length == 1, "expected 1 valid clamped fold, got " + r1.length);
		check(r1[0] == TextFoldRange(6, 9), "expected clamped [6..9]");

		// Nested inner fold [3..6] is subsumed by outer [1..10]; overlapping [10..12] merges into [1..12].
		// Adjacent [13..15] remains separate because line 13 is visible!
		final r2 = TextEditorFolding.normalize([
			TextFoldRange(13, 15),
			TextFoldRange(3, 6),
			TextFoldRange(1, 10),
			TextFoldRange(1, 5),
			TextFoldRange(10, 12)
		], 20);
		check(r2.length == 2, "expected 2 normalized folds, got " + r2.length);
		check(r2[0] == TextFoldRange(1, 12), "expected merged [1..12]");
		check(r2[1] == TextFoldRange(13, 15), "expected adjacent [13..15]");
		check(TextEditorFolding.normalize(null, 10).length == 0, "null normalizes to empty");
	}

	/** Verifies height reduction, hit testing, paragraphIndexAtY, and exact restoration on unfold. */
	public static function checkLayoutGeometryAcrossFolds():Void {
		final fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		final doc = sampleDocument(16);
		final layout = new TextEditorLayout(fonts, doc.text, 600.0, TextStyle(14.0),
			ParagraphStyle(TextWrap.None, TextAlignment.Start, 20.0), doc);
		defer layout.dispose();

		final fullHeight = layout.measure().height;
		check(near(fullHeight, 16.0 * 20.0), "full height should be 320, got " + fullHeight);

		// Fold lines 3..10 (hides 8 lines: 4, 5, 6, 7, 8, 9, 10 -> wait: 7 lines: 4..10!).
		check(layout.setFoldedRanges([TextFoldRange(3, 10)]), "setting fold should report change");
		check(layout.validate() == null, "layout valid after folding: " + layout.validate());
		check(!layout.isLineHidden(3), "fold header line 3 stays visible");
		check(layout.isLineHidden(4), "line 4 should be hidden");
		check(layout.isLineHidden(10), "line 10 should be hidden");
		check(!layout.isLineHidden(11), "line 11 stays visible");
		check(layout.foldStartingAt(3) == TextFoldRange(3, 10), "foldStartingAt(3)");
		check(layout.foldContaining(7) == TextFoldRange(3, 10), "foldContaining(7)");
		check(layout.foldContaining(3) == null, "header is not inside hidden body");
		check(layout.nextVisibleLine(3, 1) == 11, "nextVisibleLine(3, +1) -> 11");
		check(layout.nextVisibleLine(11, -1) == 3, "nextVisibleLine(11, -1) -> 3");

		final foldedHeight = layout.measure().height;
		check(near(foldedHeight, 9.0 * 20.0), "folded height should be 180, got " + foldedHeight);

		// Line 11 sits immediately below line 3 at y = 80.
		check(near(layout.paragraphCaret(3).y, layout.paragraphCaret(2).y + 20.0), "line 3 right below line 2");
		check(near(layout.paragraphCaret(11).y, layout.paragraphCaret(3).y + 20.0), "line 11 right below line 3");
		check(layout.paragraphIndexAtY(layout.paragraphCaret(3).y + 1.0) == 3, "y on line 3 maps to 3");
		check(layout.paragraphIndexAtY(layout.paragraphCaret(11).y + 1.0) == 11, "y on line 11 maps to 11");

		// Paint and hit-test the inline `…` pill on header line 3.
		final canvas = Canvas();
		layout.paint(canvas, Color.fromBytes(220, 220, 220), 0.0, 400.0, 0.0, 600.0);
		final headerEnd = doc.paragraphRangeAtIndex(3).end;
		final endCaret = layout.caret(TextPosition(headerEnd, 0));
		final pillHit = layout.foldedPillAt(endCaret.x + 12.0, endCaret.y);
		check(pillHit != null && pillHit == TextFoldRange(3, 10), "inline fold pill hit-test failed");
		check(layout.foldedPillAt(4.0, endCaret.y) == null, "text start must not hit fold pill");

		// Selection spanning across a fold skips hidden lines.
		final selRects = layout.selectionRects(TextPosition(doc.paragraphRangeAtIndex(2).start, 0),
			TextPosition(doc.paragraphRangeAtIndex(12).end, 0), 0.0, 400.0);
		check(selRects.length == 4, "selection should cover lines 2, 3, 11, 12 only; got " + selRects.length);

		// Fold tail of file (lines 12..15) and verify clicking below bottom stays on line 12.
		check(layout.setFoldedRanges([TextFoldRange(3, 10), TextFoldRange(12, 15)]), "add tail fold");
		final tailHit = layout.hitTest(10.0, 999.0);
		check(doc.paragraphIndexAtOffset(tailHit.offset) == 12, "click past bottom stays on last visible line 12");

		// Unfold all restores original height without re-shaping loss.
		check(layout.setFoldedRanges([]), "unfolding should report change");
		check(layout.validate() == null, "layout valid after unfold");
		check(near(layout.measure().height, fullHeight), "height restored on unfold");
	}

	/** Verifies Up/Down caret skipping hidden lines and auto-unfold on navigation or edit. */
	public static function checkCaretSkippingAndAutoUnfold():Void {
		final fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		final doc = sampleDocument(15);
		final editor = new TextEditorState(fonts, doc.text, TextStyle(14.0),
			ParagraphStyle(TextWrap.None, TextAlignment.Start, 20.0));
		defer editor.dispose();

		final unfolded:Array<TextFoldRange> = [];
		editor.onUnfoldRange = r -> unfolded.push(r);
		check(editor.setFoldedRanges([TextFoldRange(2, 9)]), "fold [2..9]");

		// Place caret on fold header line 2.
		editor.setSelection(editor.documentOffsets().paragraphRangeAtIndex(2).start,
			editor.documentOffsets().paragraphRangeAtIndex(2).start);
		check(unfolded.length == 0, "placing caret on header must not unfold");

		// Press Down -> skips lines 3..9 and lands on line 10!
		check(editor.moveCaretVertically(1, false), "Down moves off header");
		check(editor.documentOffsets().paragraphIndexAtOffset(editor.selectionFocus) == 10,
			"Down should skip hidden lines 3..9 and land on line 10");
		check(unfolded.length == 0, "Down skipping fold must not unfold");

		// Press Up -> skips lines 9..3 and lands back on line 2!
		check(editor.moveCaretVertically(-1, false), "Up moves back over fold");
		check(editor.documentOffsets().paragraphIndexAtOffset(editor.selectionFocus) == 2,
			"Up should skip hidden lines 9..3 and land on line 2");
		check(unfolded.length == 0, "Up skipping fold must not unfold");

		// Programmatic navigation into hidden line 5 auto-unfolds [2..9].
		final hiddenOffset = editor.documentOffsets().paragraphRangeAtIndex(5).start;
		editor.setSelection(hiddenOffset, hiddenOffset);
		check(unfolded.length == 1 && unfolded[0] == TextFoldRange(2, 9), "setSelection auto-unfolds [2..9]");
		check(!editor.layout.isLineHidden(5), "line 5 is now visible");

		// Re-fold and verify editing inside a hidden line auto-unfolds.
		unfolded.truncate(0);
		check(editor.setFoldedRanges([TextFoldRange(2, 9)]), "re-fold [2..9]");
		final editStart = editor.documentOffsets().paragraphRangeAtIndex(6).start;
		editor.replace(editStart, editStart, "X");
		check(unfolded.length == 1 && unfolded[0] == TextFoldRange(2, 9), "edit inside fold auto-unfolds");
		check(!editor.layout.isLineHidden(6), "line 6 is visible after edit");
	}

	/** Verifies folding works cleanly on virtualized (gap-backed) large documents. */
	public static function checkVirtualizedGapFolding():Void {
		final fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(TestFiles.TEXT_FONT);

		final doc = sampleDocument(200);
		final prevLimit = TextEditorLayout.exactLimit;
		final prevLines = TextEditorLayout.exactLines;
		TextEditorLayout.exactLimit = 0;
		TextEditorLayout.exactLines = 0;
		final layout = new TextEditorLayout(fonts, doc.text, 600.0, TextStyle(14.0),
			ParagraphStyle(TextWrap.None, TextAlignment.Start, 20.0), doc);
		TextEditorLayout.exactLimit = prevLimit;
		TextEditorLayout.exactLines = prevLines;
		defer layout.dispose();

		final fullHeight = layout.measure().height;
		check(layout.setFoldedRanges([TextFoldRange(50, 149)]), "fold gap range [50..149]");
		check(layout.validate() == null, "virtualized layout valid after fold: " + layout.validate());
		final foldedHeight = layout.measure().height;
		check(near(foldedHeight, fullHeight - 99.0 * 20.0, 2.0),
			'expected height reduced by 99 rows ($fullHeight -> $foldedHeight)');
		check(layout.setFoldedRanges([]), "unfold gap range");
		check(layout.validate() == null, "virtualized layout valid after unfold");
		check(near(layout.measure().height, fullHeight, 2.0), "virtualized height restored");
	}
}

#if !wasm
@:test function editorFoldingNormalization():Void
	EditorFoldingTests.checkNormalization();

@:test function editorFoldingGeometry():Void
	EditorFoldingTests.checkLayoutGeometryAcrossFolds();

@:test function editorFoldingCaretAndUnfold():Void
	EditorFoldingTests.checkCaretSkippingAndAutoUnfold();

@:test function editorFoldingVirtualizedGaps():Void
	EditorFoldingTests.checkVirtualizedGapFolding();
#end

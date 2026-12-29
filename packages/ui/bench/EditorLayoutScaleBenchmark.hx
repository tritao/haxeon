import haxeon.editor.TextDocument;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.text.TextEditorLayout;
import std.process.Environment;
import std.text.StringBuilder;
import std.time.Instant;

/**
 * Headless micro-benchmark measuring open, O(1) snapshot, edit, and scroll+paint
 * latency on a 100,000-line document (unwrapped & wrapped) and a 200 KB single-line
 * minified JSON document.
 */
class EditorLayoutScaleBenchmark {
	static function fmtMs(seconds:Float):String {
		var ms = seconds * 1000.0;
		if (ms < 0.0)
			ms = 0.0;
		var scaled = (ms * 1000.0 + 0.5).toInt();
		var whole = (scaled / 1000).toInt();
		var frac = scaled - whole * 1000;
		var fracStr = frac < 10 ? '00$frac' : frac < 100 ? '0$frac' : '$frac';
		return '$whole.$fracStr';
	}

	static function percentile(samples:Array<Float>, p:Float):Float {
		var sorted = samples.copy();
		sorted.sort((a, b) -> std.Comparison.compare(a, b));
		if (sorted.length == 0)
			return 0.0;
		var idx = ((sorted.length - 1) * p).toInt().clamp(0, sorted.length - 1);
		return sorted[idx];
	}

	static function meanOf(samples:Array<Float>):Float {
		if (samples.length == 0)
			return 0.0;
		var sum = 0.0;
		for (v in samples)
			sum += v;
		return sum / samples.length;
	}

	static function build100kDoc():String {
		var sb = StringBuilder();
		for (i in 0...100000)
			sb.append('function step_$i(dt:Float):Bool { return dt > 0.0 && count == $i; } // line $i\n');
		return sb.toString();
	}

	static function build200kSingleLine():String {
		var sb = StringBuilder();
		sb.append("[");
		var i = 0;
		while (sb.byteLength() < 200000) {
			if (i > 0)
				sb.append(",");
			sb.append('{"id":$i,"name":"node_${i % 997}","active":${i % 2 == 0},"tag":"α🙂"}');
			i++;
		}
		sb.append("]");
		return sb.toString();
	}

	static function benchLargeDoc(fonts:FontCollection, text:String, label:String, wrap:TextWrap):Void {
		var tDoc = Instant.now();
		var doc = new TextDocument(text);
		var docElapsed = tDoc.elapsed();

		var tSnap = Instant.now();
		for (_ in 0...1000)
			doc.snapshot();
		var snapPerOp = tSnap.elapsed() / 1000.0;

		var buffer = doc.storage();
		var tOpen = Instant.now();
		var layout = new TextEditorLayout(fonts, text, 640.0, TextStyle(14.0),
			ParagraphStyle(wrap, TextAlignment.Start, 20.0), buffer);
		var openElapsed = tOpen.elapsed();
		var openRealized = layout.realizedCount;

		// Scroll to middle (line 50,000) and run 200 incremental edits
		var midRange = doc.paragraphRangeAtIndex(50000);
		var editPos = midRange.start + 12;
		layout.setViewport(50000.0 * 20.0, 600.0);

		var editSamples:Array<Float> = [];
		for (i in 0...200) {
			var oldLen = buffer.codepointCount;
			var inserted = i % 20 == 0 ? "\n" : "x";
			var t0 = Instant.now();
			doc.replace(editPos + i, editPos + i, inserted);
			layout.setTextAfterEdit(buffer, editPos + i, editPos + i, editPos + i, editPos + i + 1, oldLen);
			editSamples.push(t0.elapsed());
		}

		// Scroll 100 frames (each 120 px) with canvas paint + eviction
		var canvas = Canvas();
		var ink = Color.fromBytes(220, 224, 232);
		var scrollSamples:Array<Float> = [];
		var peakRealized = layout.realizedCount;
		var scrollY = 0.0;
		for (_ in 0...100) {
			var t0 = Instant.now();
			layout.setViewport(scrollY, 600.0);
			layout.paint(canvas, ink, scrollY, scrollY + 600.0, 0.0, 640.0);
			canvas.reset();
			scrollSamples.push(t0.elapsed());
			if (layout.realizedCount > peakRealized)
				peakRealized = layout.realizedCount;
			scrollY += 120.0;
		}

		println('=== $label (lines=${doc.paragraphCount()}, bytes=${doc.utf8ByteLength}) ===');
		println('  doc_build_ms=${fmtMs(docElapsed)} snapshot_avg_ms=${fmtMs(snapPerOp)} '
			+ 'layout_open_ms=${fmtMs(openElapsed)} open_realized=$openRealized');
		println('  edit_200: mean_ms=${fmtMs(meanOf(editSamples))} '
			+ 'p50_ms=${fmtMs(percentile(editSamples, 0.5))} '
			+ 'p95_ms=${fmtMs(percentile(editSamples, 0.95))}');
		println('  scroll_paint_100: mean_ms=${fmtMs(meanOf(scrollSamples))} '
			+ 'p50_ms=${fmtMs(percentile(scrollSamples, 0.5))} '
			+ 'p95_ms=${fmtMs(percentile(scrollSamples, 0.95))} '
			+ 'peak_realized=$peakRealized final_realized=${layout.realizedCount} evicted=${layout.evictedCount}');
		layout.dispose();
	}

	static function benchSingleLine200k(fonts:FontCollection, text:String):Void {
		var tDoc = Instant.now();
		var doc = new TextDocument(text);
		var docElapsed = tDoc.elapsed();
		var buffer = doc.storage();

		var tOpen = Instant.now();
		var layout = new TextEditorLayout(fonts, text, 640.0, TextStyle(14.0),
			ParagraphStyle(TextWrap.WordCharacter, TextAlignment.Start, 20.0), buffer);
		var openElapsed = tOpen.elapsed();
		var openRealized = layout.realizedCount;
		var pieceCount = layout.segmentStarts().length;

		var editPos = 100000;
		layout.caret(new haxeon.ui.TextLayout.TextPosition(editPos, 0));
		var editSamples:Array<Float> = [];
		for (i in 0...100) {
			var oldLen = buffer.codepointCount;
			var t0 = Instant.now();
			doc.replace(editPos + i, editPos + i, "a");
			layout.setTextAfterEdit(buffer, editPos + i, editPos + i, editPos + i, editPos + i + 1, oldLen);
			editSamples.push(t0.elapsed());
		}

		var canvas = Canvas();
		var ink = Color.fromBytes(220, 224, 232);
		var scrollSamples:Array<Float> = [];
		var scrollY = 0.0;
		for (_ in 0...50) {
			var t0 = Instant.now();
			layout.setViewport(scrollY, 600.0);
			layout.paint(canvas, ink, scrollY, scrollY + 600.0, 0.0, 640.0);
			canvas.reset();
			scrollSamples.push(t0.elapsed());
			scrollY += 200.0;
		}

		println('=== 200KB single-line minified JSON (bytes=${doc.utf8ByteLength}, pieces=$pieceCount) ===');
		println('  doc_build_ms=${fmtMs(docElapsed)} layout_open_ms=${fmtMs(openElapsed)} '
			+ 'open_realized=$openRealized');
		println('  edit_100: mean_ms=${fmtMs(meanOf(editSamples))} '
			+ 'p50_ms=${fmtMs(percentile(editSamples, 0.5))} '
			+ 'p95_ms=${fmtMs(percentile(editSamples, 0.95))}');
		println('  scroll_paint_50: mean_ms=${fmtMs(meanOf(scrollSamples))} '
			+ 'p50_ms=${fmtMs(percentile(scrollSamples, 0.5))} '
			+ 'p95_ms=${fmtMs(percentile(scrollSamples, 0.95))} '
			+ 'final_realized=${layout.realizedCount} evicted=${layout.evictedCount}');
		layout.dispose();
	}

	static function main():Int {
		var fontPath = Environment.variable("NKUI_TEST_FONT_PATH");
		if (fontPath == null)
			fontPath = "../assets/fonts/IBMPlexSans-Regular.ttf";
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.add(fontPath);

		var text100k = build100kDoc();
		benchLargeDoc(fonts, text100k, "100k-line unwrapped", TextWrap.None);
		benchLargeDoc(fonts, text100k, "100k-line wrapped", TextWrap.WordCharacter);

		var text200k = build200kSingleLine();
		benchSingleLine200k(fonts, text200k);
		return 0;
	}
}

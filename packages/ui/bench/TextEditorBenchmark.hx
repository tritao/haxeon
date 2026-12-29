import haxeon.editor.TextDocument;
import haxeon.platform.app.PlatformClock;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextStyle;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.core.UiKey;
import haxeon.ui.widgets.text.TextDecoration;
import haxeon.ui.widgets.text.TextEditorState;
import haxeon.ui.widgets.text.TextField;
import haxeon.ui.widgets.text.TextField.TextFieldState;
import std.process.Environment;

/**
 * Large-document TextEditor typing-latency benchmark.
 *
 * Exercises single-character ASCII typing (lowercase, uppercase, digits, spaces, punctuation),
 * Backspace, and Enter (newline) edits inside a 1,000-line (~45 KB) mixed code/prose document
 * in unwrapped (`TextWrap.None`), wrapped (`TextWrap.WordCharacter`), and syntax-highlighted
 * (`paintRunProvider` + `decorationProvider` + `Canvas` paint) modes with
 * `AccessibilityProjection` enabled.
 */
class TextEditorBenchmark {
	static inline final viewportWidth:Float = 720.0;
	static inline final viewportHeight:Float = 540.0;
	static inline final totalLines:Int = 1000;
	static inline final editLineIndex:Int = 500;
	static inline final warmupChars:Int = 12;
	static inline final asciiTypingCount:Int = 120;
	static inline final backspaceCount:Int = 30;
	static inline final enterCount:Int = 20;

	static final asciiSequence:Array<String> = [
		"f", "u", "n", "c", "t", "i", "o", "n", " ", "c", "o", "m", "p", "u", "t", "e",
		"D", "e", "l", "t", "a", "(", "x", "0", ":", "I", "n", "t", ",", " ", "Y", "1",
		":", "F", "l", "o", "a", "t", ")", ":", "B", "o", "o", "l", " ", "{", " ", "r",
		"e", "t", "u", "r", "n", " ", "x", "0", " ", "+", " ", "4", "2", " ", ">", "=",
		" ", "Y", "1", " ", "&", "&", " ", "!", "d", "o", "n", "e", ";", " ", "}", " ",
		"/", "/", " ", "T", "O", "D", "O", ":", " ", "c", "h", "e", "c", "k", " ", "#",
		"7", "8", "9", " ", "[", "O", "K", "-", "v", "2", ".", "5", "]", " ", "?", " ",
		"@", "A", "B", "C", "_", "z", "9", "!"
	];

	static function main():Int {
		var fontPath = Environment.variable("NKUI_TEST_FONT_PATH");
		if (fontPath == null) {
			println("text-editor-bench: NKUI_TEST_FONT_PATH is required");
			return 2;
		}

		var fonts = FontCollection.create();
		fonts.add(fontPath);

		var okUnwrapped = runMode(fonts, "unwrapped", TextWrap.None);
		var okWrapped = runMode(fonts, "wrapped", TextWrap.WordCharacter);
		var okSyntax = runSyntaxHighlightedMode(fonts);

		fonts.dispose();
		if (!okUnwrapped || !okWrapped || !okSyntax) {
			println("text-editor-bench: FAILED");
			return 1;
		}
		println("text-editor-bench: PASS");
		return 0;
	}

	static function buildLine(i:Int):String {
		var kind = i % 8;
		if (kind == 0) return 'function processFrame_$i(dt:Float, count:Int):Bool {';
		if (kind == 1) return '    var delta = (dt * 1000.0) + count * 0.25; // line $i';
		if (kind == 2) return '    // Prose note #$i: Latency stays low across ASCII edits.';
		if (kind == 3) return '    if (delta >= 16.67 && !paused) return flushBatch($i);';
		if (kind == 4) return '    var header = "Section[$i]: alpha, Beta, GAMMA (0-9)";';
		if (kind == 5) return '    for (idx in 0...items.length) total += items[idx].cost;';
		if (kind == 6) return '    /* Diagnostics: p50/p95/p99 check at offset $i; ok! */';
		return '    return total > 0 && header.length != 0; // end #$i';
	}

	static function runMode(fonts:FontCollection, modeName:String, wrapMode:TextWrap):Bool {
		var prefixLines:Array<String> = [];
		var suffixLines:Array<String> = [];
		for (i in 0...totalLines) {
			if (i < editLineIndex) prefixLines.push(buildLine(i));
			else suffixLines.push(buildLine(i));
		}
		var prefix = prefixLines.join("\n") + "\n";
		var suffix = suffixLines.join("\n");
		var initialText = prefix + suffix;
		var prefixCodepoints = prefix.codePointCount();

		var style = new LayoutStyle {
			width = LayoutAxis.fixed(viewportWidth),
			height = LayoutAxis.fixed(viewportHeight)
		};
		var frame = new LayoutFrame(viewportWidth, viewportHeight);
		var field = new TextField(initialText,
			style:,
			label: 'Benchmark Editor ($modeName)',
			textStyle: new TextStyle(14.0),
			multiline: true,
			wrap: wrapMode);

		// Enable AccessibilityProjection on initial submit via verifyRetentionEvery = 1,
		// then turn off retention double-builds while keeping AccessibilityProjection active.
		var ui = new UiContext(LayoutSession.create(), fonts) {
			verifyRetentionEvery = 1,
			onRetentionMismatch =
				difference -> throw new Exception('[$modeName] retention/accessibility mismatch: $difference')
		};

		var root = ui.submit(field, frame);
		if (!ui.focusWidget(root.id))
			throw new Exception('[$modeName] failed to focus TextField');
		ui.submit(field, frame);

		var editorState:TextFieldState = ui.mountState(root.id, TextFieldState);
		var editor:TextEditorState = cast editorState.editor;
		editor.placeCaret(prefixCodepoints, false);
		ui.submit(field, frame);

		// Keep AccessibilityProjection alive without per-frame full-rebuild verification overhead.
		ui.verifyRetentionEvery = 0;

		var inserted:Array<String> = [];

		// Warmup (not timed)
		for (w in 0...warmupChars) {
			var ch = asciiSequence[w % asciiSequence.length];
			ui.text(UiEventKind.TextInput, ch);
			inserted.push(ch);
			ui.submit(field, frame);
		}
		for (_ in 0...warmupChars) {
			ui.key(UiEventKind.KeyDown, UiKey.Backspace);
			inserted.pop();
			ui.submit(field, frame);
		}

		var allInputMs:Array<Float> = [];
		var allSubmitMs:Array<Float> = [];
		var allTotalMs:Array<Float> = [];

		var asciiInputMs:Array<Float> = [];
		var asciiSubmitMs:Array<Float> = [];
		var asciiTotalMs:Array<Float> = [];

		var bsInputMs:Array<Float> = [];
		var bsSubmitMs:Array<Float> = [];
		var bsTotalMs:Array<Float> = [];

		var enterInputMs:Array<Float> = [];
		var enterSubmitMs:Array<Float> = [];
		var enterTotalMs:Array<Float> = [];

		var axChangedFrames = 0;
		var totalLayoutSolves = 0;
		var totalEdits = 0;

		// Phase 1: Single-character ASCII typing (a-z, A-Z, 0-9, spaces, punctuation)
		for (i in 0...asciiTypingCount) {
			var ch = asciiSequence[i % asciiSequence.length];
			var t0 = PlatformClock.now();
			ui.text(UiEventKind.TextInput, ch);
			var t1 = PlatformClock.now();
			ui.submit(field, frame);
			var t2 = PlatformClock.now();

			inserted.push(ch);
			var expectedCaret = prefixCodepoints + inserted.length;
			if (editor.selectionStart != expectedCaret || editor.selectionEnd != expectedCaret)
				throw new Exception('[$modeName] ASCII step $i caret mismatch: got (${editor.selectionStart}, ${editor.selectionEnd}), expected $expectedCaret');

			var inMs = (t1 - t0) * 1000.0;
			var subMs = (t2 - t1) * 1000.0;
			var totMs = (t2 - t0) * 1000.0;
			asciiInputMs.push(inMs);
			asciiSubmitMs.push(subMs);
			asciiTotalMs.push(totMs);
			allInputMs.push(inMs);
			allSubmitMs.push(subMs);
			allTotalMs.push(totMs);

			var metrics:Null<UiFrameMetrics> = ui.frameMetrics;
			if (metrics != null) {
				if (metrics.accessibilityRecordsChanged > 0) axChangedFrames++;
				totalLayoutSolves += metrics.layoutSolves;
			}
			totalEdits++;
		}

		verifyDocumentAndSemantics(modeName, "after-ascii", editor, prefix, inserted, suffix, "computeDelta");

		// Phase 2: Backspace edits
		for (i in 0...backspaceCount) {
			var t0 = PlatformClock.now();
			ui.key(UiEventKind.KeyDown, UiKey.Backspace);
			var t1 = PlatformClock.now();
			ui.submit(field, frame);
			var t2 = PlatformClock.now();

			inserted.pop();
			var expectedCaret = prefixCodepoints + inserted.length;
			if (editor.selectionStart != expectedCaret || editor.selectionEnd != expectedCaret)
				throw new Exception('[$modeName] Backspace step $i caret mismatch: got (${editor.selectionStart}, ${editor.selectionEnd}), expected $expectedCaret');

			var inMs = (t1 - t0) * 1000.0;
			var subMs = (t2 - t1) * 1000.0;
			var totMs = (t2 - t0) * 1000.0;
			bsInputMs.push(inMs);
			bsSubmitMs.push(subMs);
			bsTotalMs.push(totMs);
			allInputMs.push(inMs);
			allSubmitMs.push(subMs);
			allTotalMs.push(totMs);

			var metrics:Null<UiFrameMetrics> = ui.frameMetrics;
			if (metrics != null) {
				if (metrics.accessibilityRecordsChanged > 0) axChangedFrames++;
				totalLayoutSolves += metrics.layoutSolves;
			}
			totalEdits++;
		}

		verifyDocumentAndSemantics(modeName, "after-backspace", editor, prefix, inserted, suffix, "computeDelta");

		// Phase 3: Enter (newline) edits
		for (i in 0...enterCount) {
			var t0 = PlatformClock.now();
			ui.key(UiEventKind.KeyDown, UiKey.Enter);
			var t1 = PlatformClock.now();
			ui.submit(field, frame);
			var t2 = PlatformClock.now();

			inserted.push("\n");
			var expectedCaret = prefixCodepoints + inserted.length;
			if (editor.selectionStart != expectedCaret || editor.selectionEnd != expectedCaret)
				throw new Exception('[$modeName] Enter step $i caret mismatch: got (${editor.selectionStart}, ${editor.selectionEnd}), expected $expectedCaret');

			var inMs = (t1 - t0) * 1000.0;
			var subMs = (t2 - t1) * 1000.0;
			var totMs = (t2 - t0) * 1000.0;
			enterInputMs.push(inMs);
			enterSubmitMs.push(subMs);
			enterTotalMs.push(totMs);
			allInputMs.push(inMs);
			allSubmitMs.push(subMs);
			allTotalMs.push(totMs);

			var metrics:Null<UiFrameMetrics> = ui.frameMetrics;
			if (metrics != null) {
				if (metrics.accessibilityRecordsChanged > 0) axChangedFrames++;
				totalLayoutSolves += metrics.layoutSolves;
			}
			totalEdits++;
		}

		verifyDocumentAndSemantics(modeName, "after-enter", editor, prefix, inserted, suffix, "computeDelta");

		if (axChangedFrames == 0)
			throw new Exception('[$modeName] AccessibilityProjection recorded 0 changed frames across $totalEdits edits');

		// Final retention + accessibility projection full verification.
		ui.verifyRetentionEvery = 1;
		ui.submit(field, frame);

		var docBytes = initialText.byteLength();
		var docCodepoints = initialText.codePointCount();
		println('=== mode=$modeName lines=$totalLines doc_bytes=$docBytes doc_codepoints=$docCodepoints '
			+ 'edits=$totalEdits ax_changed_frames=$axChangedFrames layout_solves=$totalLayoutSolves ===');
		printStats(modeName, "ascii_total", asciiTotalMs);
		printStats(modeName, "ascii_input", asciiInputMs);
		printStats(modeName, "ascii_submit", asciiSubmitMs);
		printStats(modeName, "backspace_total", bsTotalMs);
		printStats(modeName, "backspace_input", bsInputMs);
		printStats(modeName, "backspace_submit", bsSubmitMs);
		printStats(modeName, "enter_total", enterTotalMs);
		printStats(modeName, "enter_input", enterInputMs);
		printStats(modeName, "enter_submit", enterSubmitMs);
		printStats(modeName, "all_total", allTotalMs);
		printStats(modeName, "all_input", allInputMs);
		printStats(modeName, "all_submit", allSubmitMs);

		ui.dispose();
		return true;
	}

	static function runSyntaxHighlightedMode(fonts:FontCollection):Bool {
		var modeName = "syntax_highlighted";
		var prefixLines:Array<String> = [];
		var suffixLines:Array<String> = [];
		for (i in 0...totalLines) {
			if (i < editLineIndex) prefixLines.push(buildLine(i));
			else suffixLines.push(buildLine(i));
		}
		var prefix = prefixLines.join("\n") + "\n";
		var suffix = suffixLines.join("\n");
		var initialText = prefix + suffix;
		var prefixCodepoints = prefix.codePointCount();

		var doc = new TextDocument(initialText);

		var defaultTextColor = Color.fromBytes(220, 224, 232);
		var keywordPaint = TextPaint.colored(Color.fromBytes(198, 120, 221));
		var identPaint = TextPaint.colored(Color.fromBytes(171, 178, 191));
		var typePaint = TextPaint.colored(Color.fromBytes(229, 192, 123));
		var operatorPaint = TextPaint.colored(Color.fromBytes(86, 182, 194));
		var stringPaint = TextPaint.colored(Color.fromBytes(152, 195, 121));
		var numberPaint = TextPaint.colored(Color.fromBytes(209, 154, 102));
		var commentPaint = TextPaint.colored(Color.fromBytes(92, 99, 112));

		var activeLineBgColor = Color.fromBytes(44, 49, 60, 128);
		var diagSquiggleColor = Color.fromBytes(224, 108, 117);
		var linkUnderlineColor = Color.fromBytes(97, 175, 239);

		var colorProviderCalls = 0;
		var decorationProviderCalls = 0;

		var paintRunProvider = (start:Int, end:Int) -> {
			colorProviderCalls++;
			return tokenizeCodeChunk(doc, start, end,
				keywordPaint, identPaint, typePaint, operatorPaint,
				stringPaint, numberPaint, commentPaint);
		};

		var decorationProvider = (start:Int, end:Int) -> {
			decorationProviderCalls++;
			return buildChunkDecorations(doc, start, end,
				activeLineBgColor, diagSquiggleColor, linkUnderlineColor);
		};

		var style = new LayoutStyle {
			width = LayoutAxis.fixed(viewportWidth),
			height = LayoutAxis.fixed(viewportHeight)
		};
		var frame = new LayoutFrame(viewportWidth, viewportHeight);
		var field = new TextField(style:,
			label: 'Benchmark Editor ($modeName)',
			textStyle: new TextStyle(14.0),
			multiline: true,
			document: doc,
			wrap: TextWrap.None,
			codeWordBoundaries: true,
			paintRunProvider:,
			decorationProvider:);

		var ui = new UiContext(LayoutSession.create(), fonts) {
			verifyRetentionEvery = 1,
			onRetentionMismatch =
				difference -> throw new Exception('[$modeName] retention/accessibility mismatch: $difference')
		};

		var root = ui.submit(field, frame);
		if (!ui.focusWidget(root.id))
			throw new Exception('[$modeName] failed to focus TextField');
		ui.submit(field, frame);

		var editorState:TextFieldState = ui.mountState(root.id, TextFieldState);
		var editor:TextEditorState = cast editorState.editor;
		editor.placeCaret(prefixCodepoints, false);
		ui.submit(field, frame);

		ui.verifyRetentionEvery = 0;

		var canvas = new Canvas();
		var paintViewport = () -> {
			var minY = editor.scrollOffsetY;
			if (minY <= 0.0) {
				var caret = editor.layout.caret(new TextPosition(editor.selectionFocus, 0));
				minY = (caret.y - viewportHeight * 0.5).max(0.0);
			}
			var maxY = minY + viewportHeight;
			// Matches TextField's two-pass paint: background decorations behind text,
			// then text + foreground ranges + foreground decorations (underline/wavy),
			// then reset canvas for the next frame.
			editor.layout.paintDecorations(canvas, true, minY, maxY, 0.0, viewportWidth);
			editor.layout.paint(canvas, defaultTextColor, minY, maxY, 0.0, viewportWidth, false);
			canvas.reset();
		};

		var inserted:Array<String> = [];

		// Warmup (not timed)
		for (w in 0...warmupChars) {
			var ch = asciiSequence[w % asciiSequence.length];
			ui.text(UiEventKind.TextInput, ch);
			inserted.push(ch);
			ui.submit(field, frame);
			paintViewport();
		}
		for (_ in 0...warmupChars) {
			ui.key(UiEventKind.KeyDown, UiKey.Backspace);
			inserted.pop();
			ui.submit(field, frame);
			paintViewport();
		}

		// Reset provider counters after warmup so counts reflect measured keystrokes only.
		colorProviderCalls = 0;
		decorationProviderCalls = 0;

		var allInputMs:Array<Float> = [];
		var allSubmitMs:Array<Float> = [];
		var allPaintMs:Array<Float> = [];
		var allTotalMs:Array<Float> = [];

		var asciiInputMs:Array<Float> = [];
		var asciiSubmitMs:Array<Float> = [];
		var asciiPaintMs:Array<Float> = [];
		var asciiTotalMs:Array<Float> = [];

		var bsInputMs:Array<Float> = [];
		var bsSubmitMs:Array<Float> = [];
		var bsPaintMs:Array<Float> = [];
		var bsTotalMs:Array<Float> = [];

		var enterInputMs:Array<Float> = [];
		var enterSubmitMs:Array<Float> = [];
		var enterPaintMs:Array<Float> = [];
		var enterTotalMs:Array<Float> = [];

		var axChangedFrames = 0;
		var totalLayoutSolves = 0;
		var totalEdits = 0;

		// Phase 1: Single-character ASCII typing
		for (i in 0...asciiTypingCount) {
			var ch = asciiSequence[i % asciiSequence.length];
			var t0 = PlatformClock.now();
			ui.text(UiEventKind.TextInput, ch);
			var t1 = PlatformClock.now();
			ui.submit(field, frame);
			var t2 = PlatformClock.now();
			paintViewport();
			var t3 = PlatformClock.now();

			inserted.push(ch);
			var expectedCaret = prefixCodepoints + inserted.length;
			if (editor.selectionStart != expectedCaret || editor.selectionEnd != expectedCaret)
				throw new Exception('[$modeName] ASCII step $i caret mismatch: got (${editor.selectionStart}, ${editor.selectionEnd}), expected $expectedCaret');

			var inMs = (t1 - t0) * 1000.0;
			var subMs = (t2 - t1) * 1000.0;
			var pntMs = (t3 - t2) * 1000.0;
			var totMs = (t3 - t0) * 1000.0;
			asciiInputMs.push(inMs);
			asciiSubmitMs.push(subMs);
			asciiPaintMs.push(pntMs);
			asciiTotalMs.push(totMs);
			allInputMs.push(inMs);
			allSubmitMs.push(subMs);
			allPaintMs.push(pntMs);
			allTotalMs.push(totMs);

			var metrics:Null<UiFrameMetrics> = ui.frameMetrics;
			if (metrics != null) {
				if (metrics.accessibilityRecordsChanged > 0) axChangedFrames++;
				totalLayoutSolves += metrics.layoutSolves;
			}
			totalEdits++;
		}

		verifyDocumentAndSemantics(modeName, "after-ascii", editor, prefix, inserted, suffix, "computeDelta");

		// Phase 2: Backspace edits
		for (i in 0...backspaceCount) {
			var t0 = PlatformClock.now();
			ui.key(UiEventKind.KeyDown, UiKey.Backspace);
			var t1 = PlatformClock.now();
			ui.submit(field, frame);
			var t2 = PlatformClock.now();
			paintViewport();
			var t3 = PlatformClock.now();

			inserted.pop();
			var expectedCaret = prefixCodepoints + inserted.length;
			if (editor.selectionStart != expectedCaret || editor.selectionEnd != expectedCaret)
				throw new Exception('[$modeName] Backspace step $i caret mismatch: got (${editor.selectionStart}, ${editor.selectionEnd}), expected $expectedCaret');

			var inMs = (t1 - t0) * 1000.0;
			var subMs = (t2 - t1) * 1000.0;
			var pntMs = (t3 - t2) * 1000.0;
			var totMs = (t3 - t0) * 1000.0;
			bsInputMs.push(inMs);
			bsSubmitMs.push(subMs);
			bsPaintMs.push(pntMs);
			bsTotalMs.push(totMs);
			allInputMs.push(inMs);
			allSubmitMs.push(subMs);
			allPaintMs.push(pntMs);
			allTotalMs.push(totMs);

			var metrics:Null<UiFrameMetrics> = ui.frameMetrics;
			if (metrics != null) {
				if (metrics.accessibilityRecordsChanged > 0) axChangedFrames++;
				totalLayoutSolves += metrics.layoutSolves;
			}
			totalEdits++;
		}

		verifyDocumentAndSemantics(modeName, "after-backspace", editor, prefix, inserted, suffix, "computeDelta");

		// Phase 3: Enter (newline) edits
		for (i in 0...enterCount) {
			var t0 = PlatformClock.now();
			ui.key(UiEventKind.KeyDown, UiKey.Enter);
			var t1 = PlatformClock.now();
			ui.submit(field, frame);
			var t2 = PlatformClock.now();
			paintViewport();
			var t3 = PlatformClock.now();

			inserted.push("\n");
			var expectedCaret = prefixCodepoints + inserted.length;
			if (editor.selectionStart != expectedCaret || editor.selectionEnd != expectedCaret)
				throw new Exception('[$modeName] Enter step $i caret mismatch: got (${editor.selectionStart}, ${editor.selectionEnd}), expected $expectedCaret');

			var inMs = (t1 - t0) * 1000.0;
			var subMs = (t2 - t1) * 1000.0;
			var pntMs = (t3 - t2) * 1000.0;
			var totMs = (t3 - t0) * 1000.0;
			enterInputMs.push(inMs);
			enterSubmitMs.push(subMs);
			enterPaintMs.push(pntMs);
			enterTotalMs.push(totMs);
			allInputMs.push(inMs);
			allSubmitMs.push(subMs);
			allPaintMs.push(pntMs);
			allTotalMs.push(totMs);

			var metrics:Null<UiFrameMetrics> = ui.frameMetrics;
			if (metrics != null) {
				if (metrics.accessibilityRecordsChanged > 0) axChangedFrames++;
				totalLayoutSolves += metrics.layoutSolves;
			}
			totalEdits++;
		}

		verifyDocumentAndSemantics(modeName, "after-enter", editor, prefix, inserted, suffix, "computeDelta");

		if (axChangedFrames == 0)
			throw new Exception('[$modeName] AccessibilityProjection recorded 0 changed frames across $totalEdits edits');
		if (colorProviderCalls == 0)
			throw Exception('[$modeName] paintRunProvider was never called');
		if (decorationProviderCalls == 0)
			throw new Exception('[$modeName] decorationProvider was never called');

		// Final retention + accessibility projection full verification.
		ui.verifyRetentionEvery = 1;
		ui.submit(field, frame);

		var docBytes = initialText.byteLength();
		var docCodepoints = initialText.codePointCount();
		println('=== mode=$modeName lines=$totalLines doc_bytes=$docBytes doc_codepoints=$docCodepoints '
			+ 'edits=$totalEdits ax_changed_frames=$axChangedFrames layout_solves=$totalLayoutSolves '
			+ 'color_provider_calls=$colorProviderCalls decoration_provider_calls=$decorationProviderCalls ===');
		printStats(modeName, "ascii_total", asciiTotalMs);
		printStats(modeName, "ascii_input", asciiInputMs);
		printStats(modeName, "ascii_submit", asciiSubmitMs);
		printStats(modeName, "ascii_paint", asciiPaintMs);
		printStats(modeName, "backspace_total", bsTotalMs);
		printStats(modeName, "backspace_input", bsInputMs);
		printStats(modeName, "backspace_submit", bsSubmitMs);
		printStats(modeName, "backspace_paint", bsPaintMs);
		printStats(modeName, "enter_total", enterTotalMs);
		printStats(modeName, "enter_input", enterInputMs);
		printStats(modeName, "enter_submit", enterSubmitMs);
		printStats(modeName, "enter_paint", enterPaintMs);
		printStats(modeName, "all_total", allTotalMs);
		printStats(modeName, "all_input", allInputMs);
		printStats(modeName, "all_submit", allSubmitMs);
		printStats(modeName, "all_paint", allPaintMs);

		canvas.reset();
		ui.dispose();
		return true;
	}

	static function tokenizeCodeChunk(doc:TextDocument, start:Int, end:Int,
			keywordPaint:TextPaint, identPaint:TextPaint, typePaint:TextPaint, operatorPaint:TextPaint,
			stringPaint:TextPaint, numberPaint:TextPaint, commentPaint:TextPaint):Array<TextPaintRun> {
		var result:Array<TextPaintRun> = [];
		var docLen = doc.codepointCount;
		var clampedEnd = end > docLen ? docLen : end;
		var clampedStart = start < 0 ? 0 : (start > clampedEnd ? clampedEnd : start);
		if (clampedEnd <= clampedStart) return result;

		var chunk = doc.sliceCodepoints(clampedStart, clampedEnd);
		var codes:Array<Int> = [];
		for (c in chunk.codePoints()) codes.push(c);

		var n = codes.length;
		var i = 0;
		while (i < n) {
			var c = codes[i];
			// Skip whitespace
			if (c == 32 || c == 9 || c == 10 || c == 13) {
				i++;
				continue;
			}
			var tokStart = i;
			// Line comment: //
			if (c == 47 && i + 1 < n && codes[i + 1] == 47) {
				i += 2;
				while (i < n && codes[i] != 10) i++;
				result.push(TextPaintRun(clampedStart + tokStart, clampedStart + i, commentPaint));
				continue;
			}
			// Block comment: /* ... */
			if (c == 47 && i + 1 < n && codes[i + 1] == 42) {
				i += 2;
				while (i + 1 < n && !(codes[i] == 42 && codes[i + 1] == 47)) i++;
				if (i + 1 < n) i += 2;
				else i = n;
				result.push(TextPaintRun(clampedStart + tokStart, clampedStart + i, commentPaint));
				continue;
			}
			// String literal: "..."
			if (c == 34) {
				i++;
				while (i < n && codes[i] != 34 && codes[i] != 10) {
					if (codes[i] == 92 && i + 1 < n) i += 2;
					else i++;
				}
				if (i < n && codes[i] == 34) i++;
				result.push(TextPaintRun(clampedStart + tokStart, clampedStart + i, stringPaint));
				continue;
			}
			// Number literal: 0-9 (with optional decimal part)
			if (c >= 48 && c <= 57) {
				i++;
				while (i < n && codes[i] >= 48 && codes[i] <= 57) i++;
				if (i + 1 < n && codes[i] == 46 && codes[i + 1] >= 48 && codes[i + 1] <= 57) {
					i += 2;
					while (i < n && codes[i] >= 48 && codes[i] <= 57) i++;
				}
				result.push(TextPaintRun(clampedStart + tokStart, clampedStart + i, numberPaint));
				continue;
			}
			// Identifier / keyword / type
			if (isIdentStart(c)) {
				i++;
				while (i < n && isIdentContinue(codes[i])) i++;
				var paint = isKeywordToken(codes, tokStart, i)
					? keywordPaint
					: (c >= 65 && c <= 90 ? typePaint : identPaint);
				result.push(TextPaintRun(clampedStart + tokStart, clampedStart + i, paint));
				continue;
			}
			// Operator / punctuation (group common multi-char operators)
			i++;
			if (i < n) {
				var next = codes[i];
				if ((c == 62 || c == 60 || c == 33 || c == 61 || c == 43 || c == 45) && next == 61) i++;
				else if ((c == 38 && next == 38) || (c == 124 && next == 124)) i++;
				else if (c == 46 && next == 46 && i + 1 < n && codes[i + 1] == 46) i += 2;
			}
			result.push(TextPaintRun(clampedStart + tokStart, clampedStart + i, operatorPaint));
		}
		return result;
	}

	static function isIdentStart(c:Int):Bool
		return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95;

	static function isIdentContinue(c:Int):Bool
		return isIdentStart(c) || (c >= 48 && c <= 57);

	static function isKeywordToken(codes:Array<Int>, start:Int, end:Int):Bool {
		var len = end - start;
		if (len == 2) {
			var c0 = codes[start], c1 = codes[start + 1];
			return (c0 == 105 && c1 == 102) // if
				|| (c0 == 105 && c1 == 110); // in
		}
		if (len == 3) {
			var c0 = codes[start], c1 = codes[start + 1], c2 = codes[start + 2];
			return (c0 == 118 && c1 == 97 && c2 == 114) // var
				|| (c0 == 102 && c1 == 111 && c2 == 114); // for
		}
		if (len == 4) {
			var c0 = codes[start], c1 = codes[start + 1], c2 = codes[start + 2], c3 = codes[start + 3];
			return (c0 == 101 && c1 == 108 && c2 == 115 && c3 == 101) // else
				|| (c0 == 116 && c1 == 114 && c2 == 117 && c3 == 101); // true
		}
		if (len == 5) {
			var c0 = codes[start],
				c1 = codes[start + 1],
				c2 = codes[start + 2],
				c3 = codes[start + 3],
				c4 = codes[start + 4];
			return (c0 == 102 && c1 == 97 && c2 == 108 && c3 == 115 && c4 == 101) // false
				|| (c0 == 119 && c1 == 104 && c2 == 105 && c3 == 108 && c4 == 101); // while
		}
		if (len == 6) {
			return codes[start] == 114 && codes[start + 1] == 101 && codes[start + 2] == 116
				&& codes[start + 3] == 117 && codes[start + 4] == 114 && codes[start + 5] == 110; // return
		}
		if (len == 8) {
			return codes[start] == 102 && codes[start + 1] == 117 && codes[start + 2] == 110
				&& codes[start + 3] == 99 && codes[start + 4] == 116 && codes[start + 5] == 105
				&& codes[start + 6] == 111 && codes[start + 7] == 110; // function
		}
		return false;
	}

	static function buildChunkDecorations(doc:TextDocument, start:Int, end:Int,
			activeLineBgColor:Color, diagSquiggleColor:Color, linkUnderlineColor:Color):Array<TextDecoration> {
		var result:Array<TextDecoration> = [];
		var docLen = doc.codepointCount;
		var clampedEnd = end > docLen ? docLen : end;
		var clampedStart = start < 0 ? 0 : (start > clampedEnd ? clampedEnd : start);
		if (clampedEnd <= clampedStart || docLen == 0) return result;

		var firstLine = doc.paragraphIndexAtOffset(clampedStart);
		var lastLine = doc.paragraphIndexAtOffset(clampedEnd - 1);
		for (lineIdx in firstLine...(lastLine + 1)) {
			var lineRange = doc.paragraphRangeAtIndex(lineIdx);
			if (lineIdx == editLineIndex) {
				result.push(new TextDecoration(lineRange.start, lineRange.end,
					activeLineBgColor, TextDecorationKind.WholeLineBackground));
			}
			var rem = lineIdx % 10;
			if (rem == 3) {
				var decStart = lineRange.start + 4;
				if (decStart > lineRange.end) decStart = lineRange.end;
				var decEnd = decStart + 10;
				if (decEnd > lineRange.end) decEnd = lineRange.end;
				if (decEnd > decStart) {
					result.push(new TextDecoration(decStart, decEnd, diagSquiggleColor,
						TextDecorationKind.WavyUnderline));
				}
			} else if (rem == 7) {
				var decStart = lineRange.start + 4;
				if (decStart > lineRange.end) decStart = lineRange.end;
				var decEnd = decStart + 12;
				if (decEnd > lineRange.end) decEnd = lineRange.end;
				if (decEnd > decStart)
					result.push(new TextDecoration(decStart, decEnd, linkUnderlineColor, TextDecorationKind.Underline));
			}
		}
		return result;
	}

	static function verifyDocumentAndSemantics(modeName:String, stage:String, editor:TextEditorState,
			prefix:String, inserted:Array<String>, suffix:String, expectedNeedle:String):Void {
		var expectedText = prefix + inserted.join("") + suffix;
		if (editor.text != expectedText)
			throw new Exception('[$modeName][$stage] document text mismatch (actual len=${editor.text.byteLength()}, expected len=${expectedText.byteLength()})');
		var sem = editor.semanticsValue();
		var semCp = sem.codePointCount();
		if (semCp <= 0 || semCp > 8192)
			throw new Exception('[$modeName][$stage] semanticsValue codepoint count out of bounded window: $semCp');
		if (!sem.contains(expectedNeedle))
			throw new Exception('[$modeName][$stage] semanticsValue missing expected typed snippet "$expectedNeedle"');
	}

	static function printStats(modeName:String, label:String, samples:Array<Float>):Void {
		var sorted = samples.copy();
		sorted.sort((a, b) -> std.Comparison.compare(a, b));
		var sum = 0.0;
		for (v in sorted) sum += v;
		var mean = sorted.length == 0 ? 0.0 : sum / sorted.length;
		var p50 = percentile(sorted, 0.50);
		var p95 = percentile(sorted, 0.95);
		var p99 = percentile(sorted, 0.99);
		var max = sorted.length == 0 ? 0.0 : sorted[sorted.length - 1];
		println('mode=$modeName metric=$label n=${sorted.length} '
			+ 'mean_ms=${fmtMs(mean)} p50_ms=${fmtMs(p50)} p95_ms=${fmtMs(p95)} '
			+ 'p99_ms=${fmtMs(p99)} max_ms=${fmtMs(max)}');
	}

	static function percentile(sorted:Array<Float>, p:Float):Float {
		if (sorted.length == 0) return 0.0;
		var idx = ((sorted.length - 1) * p).toInt();
		if (idx < 0) idx = 0;
		if (idx >= sorted.length) idx = sorted.length - 1;
		return sorted[idx];
	}

	static function fmtMs(ms:Float):String {
		if (ms < 0.0) ms = 0.0;
		var scaled = (ms * 1000.0 + 0.5).toInt();
		var whole = (scaled / 1000).toInt();
		var frac = scaled - whole * 1000;
		var fracStr = frac < 10 ? '00$frac' : frac < 100 ? '0$frac' : '$frac';
		return '$whole.$fracStr';
	}
}

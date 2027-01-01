import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.StyledText;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextRuns;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.TextDecorationLine;
import haxeon.ui.TextStyle.TextPaint;
import haxeon.ui.TextStyle.TextPaintRun;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.AccessibilityAudit;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.SelectionArea;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextSelectionLogic;
import std.reactive.Signal;
import std.test.Expect;

/** Pure selection paint-run merging tests (runs on both host and wasm32). */
@:test function selectableTextMergesPaintRunsSafely():Void {
	var sel = Color.rgba(0.2, 0.43, 0.82, 0.55);
	var accent = Color.rgba(0.25, 0.61, 0.89, 1.0);
	var codeMark = Color.rgba(0.5, 0.5, 0.5, 0.2);

	// Plain text with no prior runs gets a single selection mark run.
	var plain = TextSelectionLogic.mergeSelectionRuns(null, 2, 7, sel);
	Expect.that(plain != null && plain.shaping.length == 0 && plain.paint.length == 1);
	if (plain != null) {
		Expect.equal(plain.paint[0].start, 2);
		Expect.equal(plain.paint[0].end, 7);
		Expect.that(plain.paint[0].paint.mark == sel);
	}

	// Overlapping two styled runs splits them cleanly and preserves color/underline while applying selection mark.
	var base = TextRuns(null, [
		TextPaintRun(0, 5, TextPaint(accent, TextDecorationLine.Underline)),
		TextPaintRun(10, 15, TextPaint(null, TextDecorationLine.None, null, codeMark))
	]);
	var merged = TextSelectionLogic.mergeSelectionRuns(base, 3, 12, sel);
	Expect.that(merged != null && merged.paint.length == 5);
	if (merged != null) {
		Expect.equal('${merged.paint[0].start}-${merged.paint[0].end}', "0-3");
		Expect.that(merged.paint[0].paint.mark == null && merged.paint[0].paint.color == accent);
		Expect.equal('${merged.paint[1].start}-${merged.paint[1].end}', "3-5");
		Expect.that(merged.paint[1].paint.mark == sel && merged.paint[1].paint.color == accent
			&& merged.paint[1].paint.decoration.has(TextDecorationLine.Underline));
		Expect.equal('${merged.paint[2].start}-${merged.paint[2].end}', "5-10");
		Expect.that(merged.paint[2].paint.mark == sel && merged.paint[2].paint.color == null);
		Expect.equal('${merged.paint[3].start}-${merged.paint[3].end}', "10-12");
		Expect.that(merged.paint[3].paint.mark == sel.compositeOver(codeMark));
		Expect.equal('${merged.paint[4].start}-${merged.paint[4].end}', "12-15");
		Expect.that(merged.paint[4].paint.mark == codeMark);
	}

	// Text value equality includes `selectable`.
	Expect.that(Text("same") == Text("same", selectable: false));
	Expect.that(Text("same", selectable: true) == Text("same", selectable: true));
	Expect.that(Text("same", selectable: false) != Text("same", selectable: true));

	// Shared TextSelectionLogic.sliceCodePoints handles ASCII, UTF-8 multi-byte, and edge ranges.
	Expect.equal(TextSelectionLogic.sliceCodePoints("Hello café world", 6, 10), "café");
	Expect.equal(TextSelectionLogic.sliceCodePoints("Hello café world", 0, 5), "Hello");
	Expect.equal(TextSelectionLogic.sliceCodePoints("Hello café world", 11, 16), "world");
	Expect.equal(TextSelectionLogic.sliceCodePoints("abc", 2, 2), "");
	Expect.equal(TextSelectionLogic.sliceCodePoints("abc", 3, 1), "");
	Expect.equal(TextSelectionLogic.sliceCodePoints("abc", -5, 2), "ab");
	Expect.equal(TextSelectionLogic.sliceCodePoints("", 0, 3), "");

	// SelectionArea and SelectionDisabled value equality.
	Expect.that(SelectionArea(Text("one")) == SelectionArea(Text("one")));
	Expect.that(SelectionArea(Text("one")) != SelectionArea(Text("two")));
	Expect.that(SelectionArea.disabled(Text("one")) == SelectionArea.disabled(Text("one")));
	Expect.that(SelectionArea.disabled(Text("one")) != SelectionArea.disabled(Text("two")));
}

#if !wasm
private class SelectablePage implements View {
	public final content:Signal<String>;
	public final followed:Array<String> = [];

	public function new(initial:String) {
		content = Signal<String>(initial);
	}

	public function build(context:BuildContext):ViewRoot {
		return Column([
			Keyed("plain", Text("Static non-selectable label", LayoutStyle {width = LayoutAxis.fixed(320)})),
			Keyed("select", Text(content.value, LayoutStyle {width = LayoutAxis.fixed(320)}, selectable: true)),
			Keyed("multi",
				Text("First line alpha\nSecond line beta", LayoutStyle {width = LayoutAxis.fixed(320)},
				selectable: true)),
			Keyed("styled",
				Text(StyledText.of("Read ").span(Text.StrongClass, "bold").plain(" and ")
				.link("docs", "docs-target")
				.plain(" with ")
				.span(Text.CodeClass, "code()")
				.plain(" wrapped across lines here"),
				LayoutStyle {width = LayoutAxis.fixed(180)},
				onLink: target -> followed.push(target),
				selectable: true)),
			Keyed("other", Button("Other", onClick: () -> {}))
		], LayoutStyle {
			width = LayoutAxis.fixed(400),
			height = LayoutAxis.fixed(360)
		}).build(context);
	}
}

function caretXFor(fonts:FontCollection, node:RenderNode, offset:Int):Float {
	var geometry = node.resolved;
	if (geometry == null) return 0.0;
	var layout = TextLayout.create(fonts, node.text ?? "", geometry.width.max(1.0), node.textStyle,
		node.paragraphStyle);
	defer layout.dispose();
	return geometry.x + layout.caret(TextPosition(offset, 0)).x;
}

function caretYFor(fonts:FontCollection, node:RenderNode, offset:Int):Float {
	var geometry = node.resolved;
	if (geometry == null) return 0.0;
	var layout = TextLayout.create(fonts, node.text ?? "", geometry.width.max(1.0), node.textStyle,
		node.paragraphStyle);
	defer layout.dispose();
	var caret = layout.caret(TextPosition(offset, 0));
	return geometry.y + caret.y + (caret.ascender + caret.descender) * 0.5;
}

@:test function selectableTextDragDoubleTripleClickCopyBlurAndLinks():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	fonts.add(TestFiles.BOLD_FONT);
	defer fonts.dispose();

	var ui = UiContext(LayoutSession.create(), fonts);
	defer ui.dispose();
	var copied:Array<String> = [];
	ui.clipboard.writeHandler = text -> copied.push(text);

	var frame = LayoutFrame(640, 480);
	var page = SelectablePage("Hello selectable café world");
	function build():View return page;
	ui.submit(KeyedRoot("selectable-page", build), frame);

	var root = ui.root;
	Expect.that(root != null);
	if (root == null) return;

	var plainNode = root.children[0];
	var selectNode = root.children[1];
	var multiNode = root.children[2];
	var styledNode = root.children[3];
	var otherButton = root.children[4];

	// 1. Non-selectable Text stays non-focusable and keeps default cursor.
	Expect.that(!plainNode.focusable, "non-selectable Text must not be focusable");
	Expect.that(plainNode.cursor == null, "non-selectable Text must not set cursor");
	Expect.that(!ui.focusWidget(plainNode.id), "non-selectable Text must reject focus");
	var plainBounds = plainNode.globalBounds();
	ui.pointerMove(plainBounds.x + 8.0, plainBounds.y + plainBounds.height * 0.5);
	Expect.equal(ui.events.cursorShape(), CursorShape.Arrow);

	// 2. Selectable Text is focusable and sets I-beam (CursorShape.Text) on hover.
	Expect.that(selectNode.focusable, "selectable Text must be focusable");
	Expect.that(selectNode.cursor == CursorShape.Text);
	var selectBounds = selectNode.globalBounds();
	var midY = selectBounds.y + selectBounds.height * 0.5;
	ui.pointerMove(selectBounds.x + 8.0, midY);
	Expect.equal(ui.events.cursorShape(), CursorShape.Text);

	// 3. Drag-selection selects the expected substring and paints theme selection highlight.
	var startX = caretXFor(fonts, selectNode, 6); // "selectable" starts at codepoint 6
	var endX = caretXFor(fonts, selectNode, 16); // "selectable" ends at codepoint 16
	ui.pointerDown(startX, midY, 0);
	ui.pointerMove(endX, midY);
	ui.pointerUp(endX, midY, 0);
	ui.submit(KeyedRoot("selectable-page", build), frame);

	root = ui.root;
	if (root == null) return Expect.fail("root missing after drag");
	selectNode = root.children[1];
	var sem = selectNode.semantics;
	Expect.that(sem != null && sem.value == "Hello selectable café world" && sem.selectionStart == 6
		&& sem.selectionEnd == 16,
		'expected value + selection 6..16, got value=${sem?.value} sel=${sem?.selectionStart}..${sem?.selectionEnd}');
	Expect.that(AccessibilityAudit.isValid(root),
		'invalid accessibility tree after SelectableText drag: '
		+ [for (issue in AccessibilityAudit.inspect(root)) issue.code + ":" + issue.message].join("; "));
	var runs = selectNode.textRuns;
	Expect.that(runs != null && runs.paint.length == 1
		&& runs.paint[0].start == 6 && runs.paint[0].end == 16
		&& runs.paint[0].paint.mark == ui.buildContext.theme.textSelection,
		"expected selection highlight mark paint run");
	Expect.that(ui.verifyRetention(frame) == null, "retention mismatch after drag selection");

	// Ctrl+C copies the dragged substring.
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 1);
	Expect.equal(copied[0], "selectable");

	// 4. Shift+Click extends the selection from existing anchor (6) to codepoint 21 ("selectable café").
	var cafeEndX = caretXFor(fonts, selectNode, 21);
	ui.pointerDown(cafeEndX, midY, 0, UiModifier.Shift);
	ui.pointerUp(cafeEndX, midY, 0, UiModifier.Shift);
	ui.submit(KeyedRoot("selectable-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 2);
	Expect.equal(copied[1], "selectable café");

	// 5. Double-click selects a word ("world").
	var wordX = caretXFor(fonts, selectNode, 24);
	ui.buildContext.gestures.advance(1.0);
	ui.pointerDown(wordX, midY, 0);
	ui.pointerUp(wordX, midY, 0);
	ui.buildContext.gestures.advance(0.1);
	ui.pointerDown(wordX, midY, 0);
	ui.pointerUp(wordX, midY, 0);
	ui.submit(KeyedRoot("selectable-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 3);
	Expect.equal(copied[2], "world");

	// 6. Triple-click selects a line in multiline text ("First line alpha").
	root = ui.root;
	if (root == null) return Expect.fail("root missing before triple-click");
	multiNode = root.children[2];
	var line1X = caretXFor(fonts, multiNode, 4);
	var line1Y = caretYFor(fonts, multiNode, 4);
	ui.buildContext.gestures.advance(1.0);
	ui.pointerDown(line1X, line1Y, 0);
	ui.pointerUp(line1X, line1Y, 0);
	ui.buildContext.gestures.advance(0.1);
	ui.pointerDown(line1X, line1Y, 0);
	ui.pointerUp(line1X, line1Y, 0);
	ui.buildContext.gestures.advance(0.1);
	ui.pointerDown(line1X, line1Y, 0);
	ui.pointerUp(line1X, line1Y, 0);
	ui.submit(KeyedRoot("selectable-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Super);
	Expect.equal(copied.length, 4);
	Expect.equal(copied[3].trim(), "First line alpha");

	// 7. Ctrl+A + Ctrl+C selects and copies all UTF-8 text.
	Expect.that(ui.focusWidget(selectNode.id));
	ui.submit(KeyedRoot("selectable-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
	ui.submit(KeyedRoot("selectable-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 5);
	Expect.equal(copied[4], "Hello selectable café world");

	// 8. Text content change clears selection safely.
	page.content.value = "Short";
	ui.submit(KeyedRoot("selectable-page", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("root missing after text change");
	selectNode = root.children[1];
	sem = selectNode.semantics;
	Expect.that(sem != null && sem.selectionStart == -1 && sem.selectionEnd == -1,
		"text content change must clear selection");
	Expect.that(selectNode.textRuns == null, "plain text must drop selection paint runs when cleared");
	Expect.that(ui.verifyRetention(frame) == null, "retention mismatch after text change");
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 5); // Nothing copied when selection is empty.

	// 9. Blur clears selection cleanly.
	ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
	ui.submit(KeyedRoot("selectable-page", build), frame);
	Expect.that(ui.focusWidget(otherButton.id));
	ui.submit(KeyedRoot("selectable-page", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("root missing after blur");
	selectNode = root.children[1];
	sem = selectNode.semantics;
	Expect.that(sem != null && sem.selectionStart == -1 && sem.selectionEnd == -1,
		"blur must clear selection");

	// 10. Clicking outside on non-focusable background clears selection.
	Expect.that(ui.focusWidget(selectNode.id));
	ui.submit(KeyedRoot("selectable-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
	ui.submit(KeyedRoot("selectable-page", build), frame);
	var rootBounds = root.globalBounds();
	ui.pointerDown(rootBounds.x + rootBounds.width - 4.0, rootBounds.y + rootBounds.height - 4.0, 0);
	ui.pointerUp(rootBounds.x + rootBounds.width - 4.0, rootBounds.y + rootBounds.height - 4.0, 0);
	ui.submit(KeyedRoot("selectable-page", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("root missing after outside click");
	selectNode = root.children[1];
	sem = selectNode.semantics;
	Expect.that(sem != null && sem.selectionStart == -1 && sem.selectionEnd == -1,
		"outside click must clear selection");

	// 11. StyledText links still click cleanly when selectable == true, while dragging selects instead.
	styledNode = root.children[3];
	Expect.equal(styledNode.children.length, 1);
	var linkNode = styledNode.children[0];
	var linkBounds = linkNode.globalBounds();
	var lx = linkBounds.x + linkBounds.width * 0.5;
	var ly = linkBounds.y + linkBounds.height * 0.5;

	// Hovering over the link shows Hand cursor; hovering over non-link text shows I-beam (Text).
	ui.pointerMove(lx, ly);
	Expect.equal(ui.events.cursorShape(), CursorShape.Hand);
	var styledBounds = styledNode.globalBounds();
	ui.pointerMove(styledBounds.x + 4.0, ly);
	Expect.equal(ui.events.cursorShape(), CursorShape.Text);

	// Plain click on the link activates `onLink`.
	ui.pointerDown(lx, ly, 0);
	ui.pointerUp(lx, ly, 0);
	Expect.equal(page.followed.join(","), "docs-target");

	// Dragging from the link suppresses `onLink`, selects across styled text, and copies.
	ui.pointerDown(linkBounds.x + 1.0, ly, 0);
	ui.pointerMove(styledBounds.x + styledBounds.width - 2.0, styledBounds.y + styledBounds.height - 4.0);
	ui.pointerUp(styledBounds.x + styledBounds.width - 2.0, styledBounds.y + styledBounds.height - 4.0, 0);
	ui.submit(KeyedRoot("selectable-page", build), frame);
	Expect.equal(page.followed.join(","), "docs-target"); // Not activated again!
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 6);
	Expect.that(copied[5].contains("docs") && copied[5].contains("code()"),
		'expected dragged link selection to contain docs and code(), got "${copied[5]}"');
	Expect.that(ui.verifyRetention(frame) == null, "retention mismatch after styled drag selection");

	// Escape clears active selection on the focused selectable Text.
	ui.key(UiEventKind.KeyDown, UiKey.Escape);
	ui.submit(KeyedRoot("selectable-page", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("root missing after Escape");
	styledNode = root.children[3];
	sem = styledNode.semantics;
	Expect.that(sem != null && sem.selectionStart == -1 && sem.selectionEnd == -1,
		"Escape must clear selection");
}

private class MountTogglePage implements View {
	public var mode:Int = 0;

	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		return switch mode {
			case 1: Text("Non-selectable zero-state text", LayoutStyle {width = LayoutAxis.fixed(200)}).build(context);
			case 2: Text("Wrapped selectable paragraph across multiple lines for backward drag testing",
				LayoutStyle {width = LayoutAxis.fixed(140)}, selectable: true).build(context);
			case 3: Text("", LayoutStyle {width = LayoutAxis.fixed(140)}, selectable: true).build(context);
			default: Column([], LayoutStyle {width = LayoutAxis.fixed(200), height = LayoutAxis.fixed(100)})
				.build(context);
		};
	}
}

@:test function selectableTextStateLifecycleWrappedBackwardDragAndEmpty():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	defer fonts.dispose();

	var ui = UiContext(LayoutSession.create(), fonts);
	defer ui.dispose();
	var copied:Array<String> = [];
	ui.clipboard.writeHandler = text -> copied.push(text);

	var frame = LayoutFrame(400, 300);
	var page = MountTogglePage();
	function build():View return page;

	// Baseline empty mount.
	ui.submit(KeyedRoot("empty", build), frame);
	var baseline = ui.buildContext.stateStore.diagnosticCounts();

	// Non-selectable Text allocates zero state entries.
	page.mode = 1;
	ui.submit(KeyedRoot("non-selectable", build), frame);
	var nonSel = ui.buildContext.stateStore.diagnosticCounts();
	Expect.that(nonSel.values <= baseline.values && nonSel.resources <= baseline.resources,
		'non-selectable Text allocated state: ${baseline.values}->${nonSel.values}, ${baseline.resources}->${nonSel.resources}');

	// Wrapped multi-line selectable Text supports backward drag across lines.
	page.mode = 2;
	ui.submit(KeyedRoot("wrapped", build), frame);
	var root = ui.root;
	if (root == null) return Expect.fail("wrapped root missing");
	var bounds = root.globalBounds();
	Expect.that(bounds.height > 30.0, 'expected wrapped text to span multiple lines, height=${bounds.height}');
	var startX = caretXFor(fonts, root, 45);
	var startY = caretYFor(fonts, root, 45);
	var endX = caretXFor(fonts, root, 8);
	var endY = caretYFor(fonts, root, 8);
	ui.pointerDown(startX, startY, 0);
	ui.pointerMove(endX, endY);
	ui.pointerUp(endX, endY, 0);
	ui.submit(KeyedRoot("wrapped", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 1);
	Expect.that(copied[0].contains("selectable paragraph"),
		'expected backward wrapped drag to contain "selectable paragraph", got "${copied[0]}"');

	// Empty selectable Text handles clicks, Ctrl+A, and Ctrl+C safely.
	page.mode = 3;
	ui.submit(KeyedRoot("empty-text", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("empty text root missing");
	var emptyBounds = root.globalBounds();
	ui.pointerDown(emptyBounds.x + 2.0, emptyBounds.y + 2.0, 0);
	ui.pointerUp(emptyBounds.x + 2.0, emptyBounds.y + 2.0, 0);
	ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 1);

	// Unmounting releases selectable Text state and its cached TextLayout.
	page.mode = 0;
	ui.submit(KeyedRoot("unmounted", build), frame);
	var after = ui.buildContext.stateStore.diagnosticCounts();
	Expect.that(after.values <= baseline.values && after.resources <= baseline.resources,
		'selectable Text leaked state after unmount: ${baseline.values}->${after.values}, ${baseline.resources}->${after.resources}');
}

private struct RetainedParagraphCard implements Component implements Equatable {
	public static final Kind = StyleType("retained-paragraph-card");
	public final label:String;

	public function new(label:String) {
		this.label = label;
	}

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot
		return Text(label, LayoutStyle {width = LayoutAxis.fixed(320)}).build(context);
}

private class SelectionAreaPage implements View {
	public var mounted:Bool = true;
	public final clicked:Array<String> = [];
	public final followed:Array<String> = [];

	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		if (!mounted) {
			return Column([], LayoutStyle {width = LayoutAxis.fixed(400), height = LayoutAxis.fixed(360)})
				.build(context);
		}
		return Column([
			Keyed("area", SelectionArea(Column([
				Keyed("p0", Text("First alpha café line", LayoutStyle {width = LayoutAxis.fixed(320)})),
				Keyed("p1", RetainedParagraphCard("Middle retained paragraph")),
				Keyed("p2", Text("Third omega\nSecond line gamma", LayoutStyle {width = LayoutAxis.fixed(320)})),
				Keyed("optout",
					SelectionArea.disabled(Text("Excluded badge", LayoutStyle {width = LayoutAxis.fixed(320)}))),
				Keyed("linked",
					Text(StyledText.of("Visit ").link("guide", "guide-target").plain(" today"),
					LayoutStyle {width = LayoutAxis.fixed(320)},
					onLink: target -> followed.push(target))),
				Keyed("inner-btn", Button("Inner", onClick: () -> clicked.push("inner")))
			], LayoutStyle {
				width = LayoutAxis.fixed(340),
				childGap = 6.0
			}),
				LayoutStyle {width = LayoutAxis.fixed(360)})),
			Keyed("outside-btn", Button("Outside", onClick: () -> clicked.push("outside"))),
			Keyed("outside-plain", Text("Outside non-selectable", LayoutStyle {width = LayoutAxis.fixed(320)}))
		], LayoutStyle {
			width = LayoutAxis.fixed(440),
			height = LayoutAxis.fixed(420)
		}).build(context);
	}
}

@:test function selectableTextSelectionAreaMultiNodeDragCopySelectAllAndClear():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	fonts.add(TestFiles.BOLD_FONT);
	defer fonts.dispose();

	var ui = UiContext(LayoutSession.create(), fonts);
	defer ui.dispose();
	var copied:Array<String> = [];
	ui.clipboard.writeHandler = text -> copied.push(text);

	var frame = LayoutFrame(640, 480);
	var page = SelectionAreaPage();
	function build():View return page;

	// Capture baseline state counts when unmounted.
	page.mounted = false;
	ui.submit(KeyedRoot("area-empty", build), frame);
	var baseline = ui.buildContext.stateStore.diagnosticCounts();

	page.mounted = true;
	ui.submit(KeyedRoot("area-page", build), frame);

	var root = ui.root;
	Expect.that(root != null);
	if (root == null) return;

	var areaNode = root.children[0];
	var areaColumn = areaNode.children[0];
	var p0 = areaColumn.children[0];
	var p1 = areaColumn.children[1];
	var p2 = areaColumn.children[2];
	var optout = areaColumn.children[3];
	var linked = areaColumn.children[4];
	var innerBtn = areaColumn.children[5];
	var outsideBtn = root.children[1];
	var outsidePlain = root.children[2];

	// 1. Participating Texts have I-beam cursor; opted-out & outside Texts remain non-selectable.
	Expect.that(areaNode.focusable, "SelectionArea container must be focusable");
	Expect.that(p0.cursor == CursorShape.Text);
	Expect.that(p1.cursor == CursorShape.Text);
	Expect.that(p2.cursor == CursorShape.Text);
	Expect.that(optout.cursor == null && !optout.focusable, "SelectionArea.disabled Text must stay non-selectable");
	Expect.that(outsidePlain.cursor == null && !outsidePlain.focusable,
		"outside plain Text must stay non-selectable");

	// 2. Forward drag across p0 -> p1 -> p2 highlights partial start, full middle, partial end.
	var p0StartX = caretXFor(fonts, p0, 6); // "alpha café line"
	var p0MidY = caretYFor(fonts, p0, 6);
	var p2EndX = caretXFor(fonts, p2, 11); // "Third omega"
	var p2MidY = caretYFor(fonts, p2, 11);

	ui.pointerDown(p0StartX, p0MidY, 0);
	ui.pointerMove(p2EndX, p2MidY);
	ui.pointerUp(p2EndX, p2MidY, 0);
	ui.submit(KeyedRoot("area-page", build), frame);

	root = ui.root;
	if (root == null) return Expect.fail("root missing after forward SelectionArea drag");
	areaNode = root.children[0];
	areaColumn = areaNode.children[0];
	p0 = areaColumn.children[0];
	p1 = areaColumn.children[1];
	p2 = areaColumn.children[2];

	var s0 = p0.semantics;
	var s1 = p1.semantics;
	var s2 = p2.semantics;
	Expect.that(s0 != null && s0.selectionStart == 6 && s0.selectionEnd == 21,
		'expected p0 selection 6..21, got ${s0?.selectionStart}..${s0?.selectionEnd}');
	Expect.that(s1 != null && s1.selectionStart == 0 && s1.selectionEnd == 25,
		'expected p1 full selection 0..25, got ${s1?.selectionStart}..${s1?.selectionEnd}');
	Expect.that(s2 != null && s2.selectionStart == 0 && s2.selectionEnd == 11,
		'expected p2 selection 0..11, got ${s2?.selectionStart}..${s2?.selectionEnd}');
	Expect.that(AccessibilityAudit.isValid(root),
		'invalid accessibility tree after SelectionArea drag: '
		+ [for (issue in AccessibilityAudit.inspect(root)) issue.code + ":" + issue.message].join("; "));
	Expect.that(p0.textRuns != null && p1.textRuns != null && p2.textRuns != null,
		"all three spanned nodes must paint selection highlight runs");
	Expect.that(ui.verifyRetention(frame) == null, "retention mismatch after forward SelectionArea drag");

	// Ctrl+C copies concatenated multi-node selection joined with "\n".
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 1);
	Expect.equal(copied[0], "alpha café line\nMiddle retained paragraph\nThird omega");

	// 3. Backward drag from p2 back up to p0 highlights the exact same span and copies in tree order.
	ui.buildContext.gestures.advance(1.0);
	ui.pointerDown(p2EndX, p2MidY, 0);
	ui.pointerMove(p0StartX, p0MidY);
	ui.pointerUp(p0StartX, p0MidY, 0);
	ui.submit(KeyedRoot("area-page", build), frame);

	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Super);
	Expect.equal(copied.length, 2);
	Expect.equal(copied[1], "alpha café line\nMiddle retained paragraph\nThird omega");

	// 4. Single-node double-click word selection inside SelectionArea ("retained" in p1).
	root = ui.root;
	if (root == null) return Expect.fail("root missing before double-click");
	p1 = root.children[0].children[0].children[1];
	var wordX = caretXFor(fonts, p1, 10);
	var wordY = caretYFor(fonts, p1, 10);
	ui.buildContext.gestures.advance(1.0);
	ui.pointerDown(wordX, wordY, 0);
	ui.pointerUp(wordX, wordY, 0);
	ui.buildContext.gestures.advance(0.1);
	ui.pointerDown(wordX, wordY, 0);
	ui.pointerUp(wordX, wordY, 0);
	ui.submit(KeyedRoot("area-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 3);
	Expect.equal(copied[2], "retained");

	// 5. Single-node triple-click line selection inside SelectionArea ("Third omega" in p2).
	root = ui.root;
	if (root == null) return Expect.fail("root missing before triple-click");
	p2 = root.children[0].children[0].children[2];
	var lineX = caretXFor(fonts, p2, 3);
	var lineY = caretYFor(fonts, p2, 3);
	ui.buildContext.gestures.advance(1.0);
	ui.pointerDown(lineX, lineY, 0);
	ui.pointerUp(lineX, lineY, 0);
	ui.buildContext.gestures.advance(0.1);
	ui.pointerDown(lineX, lineY, 0);
	ui.pointerUp(lineX, lineY, 0);
	ui.buildContext.gestures.advance(0.1);
	ui.pointerDown(lineX, lineY, 0);
	ui.pointerUp(lineX, lineY, 0);
	ui.submit(KeyedRoot("area-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 4);
	Expect.equal(copied[3].trim(), "Third omega");

	// 6. Ctrl+A selects all participating nodes in SelectionArea (excluding disabled badge).
	ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
	ui.submit(KeyedRoot("area-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 5);
	Expect.equal(copied[4],
		"First alpha café line\nMiddle retained paragraph\nThird omega\nSecond line gamma\nVisit guide today");
	Expect.that(ui.verifyRetention(frame) == null, "retention mismatch after Ctrl+A in SelectionArea");

	// 7. Escape clears selection across all participating nodes.
	ui.key(UiEventKind.KeyDown, UiKey.Escape);
	ui.submit(KeyedRoot("area-page", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("root missing after Escape");
	areaColumn = root.children[0].children[0];
	for (idx in [0, 1, 2, 4]) {
		var sem = areaColumn.children[idx].semantics;
		Expect.that(sem != null && sem.selectionStart == -1 && sem.selectionEnd == -1,
			'Escape must clear selection on participant $idx');
	}
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 5);

	// 8. Blur (focusing a button outside) clears selection across all nodes.
	ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
	ui.submit(KeyedRoot("area-page", build), frame);
	Expect.that(ui.focusWidget(outsideBtn.id));
	ui.submit(KeyedRoot("area-page", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("root missing after blur");
	areaColumn = root.children[0].children[0];
	for (idx in [0, 1, 2, 4]) {
		var sem = areaColumn.children[idx].semantics;
		Expect.that(sem != null && sem.selectionStart == -1 && sem.selectionEnd == -1,
			'blur must clear selection on participant $idx');
	}

	// 9. Outside click on non-focusable background clears selection across all nodes.
	areaNode = root.children[0];
	Expect.that(ui.focusWidget(areaNode.id));
	ui.submit(KeyedRoot("area-page", build), frame);
	ui.key(UiEventKind.KeyDown, UiKey.A, UiModifier.Control);
	ui.submit(KeyedRoot("area-page", build), frame);
	var rootBounds = root.globalBounds();
	ui.pointerDown(rootBounds.x + rootBounds.width - 4.0, rootBounds.y + rootBounds.height - 4.0, 0);
	ui.pointerUp(rootBounds.x + rootBounds.width - 4.0, rootBounds.y + rootBounds.height - 4.0, 0);
	ui.submit(KeyedRoot("area-page", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("root missing after outside click");
	areaColumn = root.children[0].children[0];
	for (idx in [0, 1, 2, 4]) {
		var sem = areaColumn.children[idx].semantics;
		Expect.that(sem != null && sem.selectionStart == -1 && sem.selectionEnd == -1,
			'outside click must clear selection on participant $idx');
	}

	// 10. Links and buttons inside SelectionArea still activate normally on plain click;
	// dragging from a link suppresses activation and selects across sibling nodes.
	linked = areaColumn.children[4];
	var linkBounds = linked.children[0].globalBounds();
	var linkMidX = linkBounds.x + linkBounds.width * 0.5;
	var linkMidY = linkBounds.y + linkBounds.height * 0.5;
	ui.pointerDown(linkMidX, linkMidY, 0);
	ui.pointerUp(linkMidX, linkMidY, 0);
	Expect.equal(page.followed.join(","), "guide-target");

	p2 = areaColumn.children[2];
	var p2TargetX = caretXFor(fonts, p2, 6);
	var p2TargetY = caretYFor(fonts, p2, 6);
	ui.pointerDown(linkMidX, linkMidY, 0);
	ui.pointerMove(p2TargetX, p2TargetY);
	ui.pointerUp(p2TargetX, p2TargetY, 0);
	ui.submit(KeyedRoot("area-page", build), frame);
	Expect.equal(page.followed.join(","), "guide-target"); // Link not activated on drag!
	ui.key(UiEventKind.KeyDown, UiKey.C, UiModifier.Control);
	Expect.equal(copied.length, 6);
	Expect.that(copied[5].contains("omega") && copied[5].contains("Visit"),
		'expected link drag selection to span p2 and linked, got "${copied[5]}"');

	root = ui.root;
	if (root == null) return Expect.fail("root missing before inner button click");
	areaColumn = root.children[0].children[0];
	innerBtn = areaColumn.children[5];
	var btnBounds = innerBtn.globalBounds();
	ui.pointerDown(btnBounds.x + btnBounds.width * 0.5, btnBounds.y + btnBounds.height * 0.5, 0);
	ui.pointerUp(btnBounds.x + btnBounds.width * 0.5, btnBounds.y + btnBounds.height * 0.5, 0);
	Expect.equal(page.clicked.join(","), "inner");

	// 11. Unmounting SelectionArea releases all state cleanly without leaks.
	page.mounted = false;
	ui.submit(KeyedRoot("area-unmounted", build), frame);
	var after = ui.buildContext.stateStore.diagnosticCounts();
	Expect.that(after.values <= baseline.values && after.resources <= baseline.resources,
		'SelectionArea leaked state after unmount: ${baseline.values}->${after.values}, ${baseline.resources}->${after.resources}');
}
#end

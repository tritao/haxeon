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
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.SelectableText.SelectableTextState;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;
import std.test.Expect;

/** Pure selection paint-run merging tests (runs on both host and wasm32). */
@:test function selectableTextMergesPaintRunsSafely():Void {
	var sel = Color.rgba(0.2, 0.43, 0.82, 0.55);
	var accent = Color.rgba(0.25, 0.61, 0.89, 1.0);
	var codeMark = Color.rgba(0.5, 0.5, 0.5, 0.2);

	// Plain text with no prior runs gets a single selection mark run.
	var plain = SelectableTextState.mergeSelectionRuns(null, 2, 7, sel);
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
	var merged = SelectableTextState.mergeSelectionRuns(base, 3, 12, sel);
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
	Expect.that(sem != null && sem.selectionStart == 6 && sem.selectionEnd == 16,
		'expected selection 6..16, got ${sem?.selectionStart}..${sem?.selectionEnd}');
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
#end

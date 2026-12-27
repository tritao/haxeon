import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.StyledText;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.AccessibilityBridge;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleState;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;
import std.test.Expect;

/** "Read the docs, or follow the guide to the whole framework." with two links, the second long enough to wrap. */
function linked():StyledText
	return StyledText.of("Read the ").link("docs", "docs").plain(", or follow ")
		.link("the guide to the whole framework", "guide").plain(".");

private class LinkPage implements View {
	public final followed:Array<String> = [];
	public final cut:Signal<Bool>;

	public function new() {
		cut = Signal<Bool>(false);
	}

	public function build(context:BuildContext):ViewRoot
		return Column([
			Keyed("linked", Text(linked(), LayoutStyle {width = LayoutAxis.fixed(220)}, null, null, null,
				target -> followed.push(target))),
			Keyed("cut", MiddleEllipsisText(StyledText.of("A long label that ends in ").link("a link", "end"),
				false))
		], LayoutStyle {width = LayoutAxis.fixed(cut.value ? 120 : 600)}).build(context);
}

// Lays text out with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/**
 * A link is a child of its text laid over its span: it takes the pointer over its glyphs alone, hover and focus in
 * text order, activates its text's `onLink`, reads as a link, and hides when a truncation cuts it out.
 */
@:test function linksAreHitFocusedAndRead():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	fonts.add(TestFiles.BOLD_FONT);
	defer fonts.dispose();
	var ui = UiContext(LayoutSession.create(), fonts);
	defer ui.dispose();
	var frame = LayoutFrame(640, 400);
	var page = LinkPage();
	function build():View return page;
	ui.submit(KeyedRoot("links", build), frame);
	var root = ui.root;
	if (root == null) return Expect.fail("check 1");
	var paragraph = root.children[0];
	if (paragraph.children.length != 2) return Expect.fail("check 2: " + paragraph.children.length);
	var docs = paragraph.children[0], guide = paragraph.children[1];
	var docsSemantics = docs.semantics, guideSemantics = guide.semantics;
	if (docsSemantics == null || docsSemantics.role != AccessibilityRole.Link || docsSemantics.label != "docs"
		|| guideSemantics == null || guideSemantics.label != "the guide to the whole framework") {
		return Expect.fail("check 3");
	}
	if (!docs.hasTextRange() || docs.textRangeStart != 9 || docs.textRangeEnd != 13) return Expect.fail("check 4");

	// Each lies over its own glyphs: the first within the paragraph's first line, the second over two lines.
	var text = paragraph.globalBounds(), docsBounds = docs.globalBounds(), guideBounds = guide.globalBounds();
	if (docsBounds.width <= 0.0 || docsBounds.width >= text.width / 2 || docsBounds.x <= text.x
		|| docsBounds.y < text.y - 0.5) {
		return Expect.fail("check 5: " + docsBounds + " in " + text);
	}
	if (guideBounds.height < docsBounds.height * 1.5) return Expect.fail("check 6: " + guideBounds);

	// Assistive technology reads each as a link inside its paragraph, at its own bounds.
	var records = AccessibilityBridge.project(root, null);
	var paragraphRecord = records.filter(record -> record.id == paragraph.id.value);
	var linkRecords = records.filter(record -> record.role == AccessibilityRole.Link);
	if (paragraphRecord.length != 1 || linkRecords.length != 3 || linkRecords[0].id != docs.id.value
		|| linkRecords[0].parentId != paragraph.id.value || linkRecords[1].id != guide.id.value) {
		return Expect.fail("check 4b: " + linkRecords.length);
	}
	if (linkRecords[0].bounds.width >= linkRecords[1].bounds.width) return Expect.fail("check 4c");

	// A press on a link activates its text's onLink with its target; a press on plain text does not.
	var x = docsBounds.x + docsBounds.width / 2, y = docsBounds.y + docsBounds.height / 2;
	ui.pointerMove(x, y);
	if (!ui.interactionStates.get(docs.id).contains(StyleState.Hovered)) return Expect.fail("check 7");
	if (ui.events.cursorShape() != CursorShape.Hand) return Expect.fail("check 8");
	ui.pointerDown(x, y, 0);
	ui.pointerUp(x, y, 0);
	if (page.followed.join(",") != "docs") return Expect.fail("check 9: " + page.followed.join(","));
	ui.pointerDown(text.x + 2, docsBounds.y + docsBounds.height / 2, 0);
	ui.pointerUp(text.x + 2, docsBounds.y + docsBounds.height / 2, 0);
	if (page.followed.length != 1) return Expect.fail("check 10");

	// Hovered, its span takes the hovered color: paint only, so the text is not laid out again.
	ui.pointerMove(x, y);
	ui.submit(KeyedRoot("links", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("check 11");
	var runs = root.children[0].textRuns;
	var tokens = ui.buildContext.theme.tokens;
	if (runs == null || runs.paint[0].paint.color != tokens.accentHover || runs.paint[1].paint.color != tokens.accent)
		return Expect.fail("check 12");
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 13");

	// A wrapped link takes the pointer over its lines' glyphs, not the corner of their union before it starts.
	var guideNode = root.children[0].children[1];
	guideBounds = guideNode.globalBounds();
	ui.pointerDown(guideBounds.x + 1, guideBounds.y + 2, 0);
	ui.pointerUp(guideBounds.x + 1, guideBounds.y + 2, 0);
	if (page.followed.length != 1) return Expect.fail("check 14: " + page.followed.join(","));
	// Its second line starts at the line's start, the union's left.
	ui.pointerDown(guideBounds.x + 2, guideBounds.y + guideBounds.height - 2, 0);
	ui.pointerUp(guideBounds.x + 2, guideBounds.y + guideBounds.height - 2, 0);
	if (page.followed.join(",") != "docs,guide") return Expect.fail("check 15: " + page.followed.join(","));

	// Tab moves through the links in text order, and Enter activates the focused one.
	ui.focusWidget(docs.id);
	ui.key(UiEventKind.KeyDown, UiKey.Tab);
	if (ui.focus.focusedId == null || !ui.focus.focusedId.equals(guide.id)) return Expect.fail("check 16");
	ui.key(UiEventKind.KeyDown, UiKey.Enter);
	if (page.followed.join(",") != "docs,guide,guide") return Expect.fail("check 17: " + page.followed.join(","));

	// A link a truncation cuts out is hidden: neither drawn nor focusable.
	var cutText = root.children[1];
	if (cutText.children.length != 1 || !cutText.children[0].isDrawn()) return Expect.fail("check 18");
	page.cut.value = true;
	ui.submit(KeyedRoot("links", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("check 19");
	var cutLink = root.children[1].children[0];
	if (cutLink.isDrawn() || ui.focusWidget(cutLink.id)) return Expect.fail("check 20");
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 21");
}
#end

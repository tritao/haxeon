import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.StyledText;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;
import std.test.Expect;

private class IconPage implements View {
	public final cut:Signal<Bool>;

	public function new() {
		cut = Signal<Bool>(false);
	}

	public function build(context:BuildContext):ViewRoot
		return Column([
			Keyed("iconed", Text(StyledText.of("Find ").icon(IconName.Search, "search").plain(" or add ")
				.icon(IconName.Plus).plain(" here"), LayoutStyle {width = LayoutAxis.fixed(400)})),
			Keyed("large",
				Text(StyledText.of("Big ").icon(IconName.Plus, null, new TextStyleOverride(null, Length.px(32.0)))
				.plain(" icon"), LayoutStyle {width = LayoutAxis.fixed(400)})),
			Keyed("cut", MiddleEllipsisText(StyledText.of("A long label that ends in an icon ").icon(IconName.Close),
				false))
		], LayoutStyle {width = LayoutAxis.fixed(cut.value ? 120 : 600)}).build(context);
}

// Lays text out with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/**
 * An inline icon is a character its text shapes as an em square, with a child of the text laid over it that paints the
 * icon: it sits on the line, takes its span's size, is read by its label in the paragraph, takes no pointer, and hides
 * when a truncation cuts it out.
 */
@:test function inlineIconsSitInTheirLines():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	defer fonts.dispose();
	var ui = UiContext(LayoutSession.create(), fonts);
	defer ui.dispose();
	var frame = LayoutFrame(640, 400);
	var page = IconPage();
	function build():View return page;
	ui.submit(KeyedRoot("icons", build), frame);
	var root = ui.root;
	if (root == null) return Expect.fail("check 1");
	var paragraph = root.children[0];
	if (paragraph.children.length != 2) return Expect.fail("check 2: " + paragraph.children.length);
	var search = paragraph.children[0], plus = paragraph.children[1];
	if (!search.hasTextRange() || search.textRangeStart != 5 || search.textRangeEnd != 6 || plus.textRangeStart != 14)
		return Expect.fail("check 3");

	// The text shapes each icon's character as an object an em square.
	var fontSize = paragraph.textStyle.fontSize;
	var runs = paragraph.textRuns;
	if (runs == null) return Expect.fail("check 4");
	var objects = runs.shaping.filter(run -> run.isObject());
	if (objects.length != 2 || objects[0].objectWidth != fontSize || objects[0].objectHeight != fontSize)
		return Expect.fail("check 5");

	// Each icon's node is that square, within its line, after the text before it.
	var text = paragraph.globalBounds(), searchBounds = search.globalBounds(), plusBounds = plus.globalBounds();
	if (Math.abs(searchBounds.width - fontSize) > 1.0 || Math.abs(searchBounds.height - fontSize) > 1.0)
		return Expect.fail("check 6: " + searchBounds + " for " + fontSize);
	if (searchBounds.x <= text.x || plusBounds.x <= searchBounds.x + searchBounds.width
		|| searchBounds.y < text.y - 0.5 || searchBounds.y + searchBounds.height > text.y + text.height + 0.5) {
		return Expect.fail("check 7: " + searchBounds + " in " + text);
	}
	if (Math.abs(searchBounds.y - plusBounds.y) > 0.5) return Expect.fail("check 8");

	// A larger span's icon is larger, and raises its line.
	var large = root.children[1], largeIcon = large.children[0].globalBounds();
	if (Math.abs(largeIcon.width - 32.0) > 1.0 || large.globalBounds().height < 32.0)
		return Expect.fail("check 9: " + largeIcon);

	// The paragraph reads the labelled icon by its label and skips the decorative one; the icons take no pointer.
	var semantics = paragraph.semantics;
	if (semantics == null || semantics.label != "Find search or add  here") return Expect.fail("check 10");
	if (search.semantics != null || search.hitTestSelf) return Expect.fail("check 11");
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 12");

	// An icon a truncation cuts out is hidden.
	var cutText = root.children[2];
	if (cutText.children.length != 1 || !cutText.children[0].isDrawn()) return Expect.fail("check 13");
	page.cut.value = true;
	ui.submit(KeyedRoot("icons", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("check 14");
	if (root.children[2].children[0].isDrawn()) return Expect.fail("check 15");
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 16");
}
#end

/** Assistive technology reads an inline icon by its label, and skips a decorative one. */
@:test function spokenTextReadsIconLabels():Void {
	Expect.that(StyledText.of("a ").icon(IconName.Close).hasIcons());
	Expect.equal(StyledText.of("a ").icon(IconName.Close, "x").spokenText(), "a x");
	Expect.equal(StyledText.of("a ").icon(IconName.Close).plain("b").spokenText(), "a b");
}

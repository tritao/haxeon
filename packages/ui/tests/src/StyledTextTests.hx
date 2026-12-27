import haxeon.ui.Length;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.StyledText;
import haxeon.ui.TextRuns;
import haxeon.ui.TextStyle;
import haxeon.ui.component.LiveText;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleValue;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.HighlightedText;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;
import std.test.Expect;

/** A class no rule styles. */
final unstyled = StyleClass("unstyled");

/** "Read this, then call code() or follow a link." in strong, code and link spans, at a local size of 20. */
function sentence():StyledText
	return StyledText.of("Read ").span(Text.StrongClass, "this").plain(", then call ").span(Text.CodeClass, "code()")
		.plain(" or follow ").span(Text.LinkClass, "a link").plain(".");

function shapingOf(runs:TextRuns):String
	return [for (run in runs.shaping) run.start + "-" + run.end + ":" + run.style.fontSize + "/"
		+ run.style.fontWeight.value
		+ (run.style.font == FontFamily.Monospace ? "m" : "")].join(",");

/** Styled text is built by appending, counts in code points, and compares by value. */
@:test function styledTextAppends():Void {
	var value = StyledText.of("é ").span(Text.StrongClass, "ünï").plain("!");
	if (value.text != "é ünï!") return Expect.fail("check 1");
	var spans = value.spans;
	if (spans == null || spans.length != 1 || spans[0].start != 2 || spans[0].end != 5) return Expect.fail("check 2");
	if (!value.equals(StyledText.of("é ").span(Text.StrongClass, "ünï").plain("!"))) return Expect.fail("check 3");
	if (value.equals(StyledText.of("é ").span(Text.EmphasisClass, "ünï").plain("!"))) return Expect.fail("check 4");
	// A string is styled text without spans, and appending nothing adds no span.
	var plain:StyledText = "plain";
	if (!plain.isPlain()
		|| !plain.equals(StyledText.of("plain").span(Text.StrongClass, ""))) {
		return Expect.fail("check 5");
	}
	// Spans of one class list share one identity.
	var again = StyledText.of("x").span(Text.StrongClass, "y").spans;
	if (again == null || again[0].identity.classes != spans[0].identity.classes) return Expect.fail("check 6");
	// Text appended to twice branches: each branch keeps its own spans, and the text both came from keeps its one.
	var base = StyledText.of("a").span(Text.StrongClass, "b");
	var first = base.span(Text.EmphasisClass, "c"), second = base.span(Text.CodeClass, "d").plain("e");
	var baseSpans = base.spans, firstSpans = first.spans, secondSpans = second.spans;
	if (baseSpans == null || firstSpans == null || secondSpans == null || baseSpans.length != 1
		|| firstSpans.length != 2 || secondSpans.length != 2) {
		return Expect.fail("check 11");
	}
	if (firstSpans[1].identity.classes == secondSpans[1].identity.classes || secondSpans[1].start != 2
		|| !base.equals(StyledText.of("a").span(Text.StrongClass, "b"))) {
		return Expect.fail("check 12");
	}
	if (!first.equals(StyledText.of("a").span(Text.StrongClass, "b").span(Text.EmphasisClass, "c")))
		return Expect.fail("check 13");
	var refused = 0;
	try {
		StyledText.marked("abcdef", Text.MarkClass, [{start: 1, end: 4}, {start: 3, end: 5}]);
	} catch (_:Exception) {
		refused++;
	}
	try {
		StyledText.marked("abc", Text.MarkClass, [{start: 1, end: 4}]);
	} catch (_:Exception) {
		refused++;
	}
	if (refused != 2) return Expect.fail("check 7");
	// A text description compares its spans by value, so a body rebuilt with equal styled text is kept.
	if (Text(sentence()) != Text(sentence())) return Expect.fail("check 8");
	if (Text(sentence()) == Text(StyledText.of(sentence().text))) return Expect.fail("check 9");
	var found = HighlightedText("Read this", "this");
	if (found != HighlightedText("Read this", "this") || found == HighlightedText("Read this", "read"))
		return Expect.fail("check 10");
}

/** A rule setting a span's lines or mark must select text spans. */
@:test function spanOnlyPropertiesNeedSpanRules():Void {
	var sheet = StyleSheet("Spans");
	try {
		sheet.rule(StyleSelector.widget(Text.Kind), [StyleValue.color(StyleProperty.TextMark, Color.rgba(1, 1, 0))]);
		return Expect.fail("check 1");
	} catch (_:Exception) {}
	sheet.rule(StyleSelector.widget(Text.SpanKind),
		[StyleValue.textDecorationLine(TextDecorationLine.Strikethrough)]);
}

private class StyledPage implements View {
	public final mark:Signal<String>;
	public final live:Signal<Int>;
	public final emphasis:Signal<Bool>;

	public function new() {
		mark = Signal<String>("call");
		live = Signal<Int>(0);
		emphasis = Signal<Bool>(false);
	}

	public function build(context:BuildContext):ViewRoot
		return Column([
			Keyed("styled", Text(sentence(), null, null, TextStyleOverride.text(Length.px(20.0)))),
			Keyed("plain", Text(StyledText.of("no ").span(unstyled, "rules").plain(" here"))),
			Keyed("found", HighlightedText("Read this, then call", mark.value)),
			Keyed("live", LiveText("live", () -> live.value == 0 ? StyledText.of("zero")
				: StyledText.of("count ").span(Text.StrongClass, '${live.value}'))),
			Keyed("restyled",
				Text(StyledText.of("same ").span(emphasis.value ? Text.EmphasisClass : Text.StrongClass,
				"text")))
		]).build(context);
}

// Lays text out with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/** Spans resolve under their paragraph's style and give the node its runs, and follow theme and sheet changes. */
@:test function spansMakeRuns():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	fonts.add(TestFiles.BOLD_FONT);
	defer fonts.dispose();
	var ui = UiContext(LayoutSession.create(), fonts);
	var frame = LayoutFrame(600, 300);
	var page = StyledPage();
	function build():View return page;
	ui.submit(KeyedRoot("styled", build), frame);
	var root = ui.root;
	if (root == null) return Expect.fail("check 1");
	var styled = root.children[0], plain = root.children[1], found = root.children[2], live = root.children[3];
	var semantics = styled.semantics;
	if (styled.text != sentence().text || semantics == null || semantics.label != styled.text)
		return Expect.fail("check 2");
	var runs = styled.textRuns;
	if (runs == null) return Expect.fail("check 3");
	// The strong and code spans shape apart, at the paragraph's local size; the link shapes as the paragraph does.
	var shaped = shapingOf(runs);
	if (shaped != "0-5:20/400,5-9:20/700,9-21:20/400,21-27:20/400m,27-45:20/400")
		return Expect.fail("check 4: " + shaped);
	// Code is marked and the link recolored and underlined; strong text paints as the paragraph does.
	var tokens = ui.buildContext.theme.tokens;
	if (runs.paint.length != 2) return Expect.fail("check 5");
	var code = runs.paint[0], link = runs.paint[1];
	if (code.start != 21 || code.end != 27 || code.paint.mark != tokens.codeBackground || code.paint.color != null)
		return Expect.fail("check 6");
	if (link.start != 38 || link.end != 44 || link.paint.color != tokens.accent
		|| !link.paint.decoration.has(TextDecorationLine.Underline)) {
		return Expect.fail("check 7");
	}
	// Spans no rule styles give no runs.
	if (plain.textRuns != null) return Expect.fail("check 8");
	// A search marks its matches with paint alone, as text.
	var marks = found.textRuns;
	if (found.visualKind != LayoutVisualKind.Text || marks == null || marks.shaping.length != 0
		|| marks.paint.length != 1
		|| marks.paint[0].start != 16
		|| marks.paint[0].paint.mark != tokens.textHighlight) {
		return Expect.fail("check 9");
	}
	if (live.textRuns != null) return Expect.fail("check 10");
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 11");

	// A token change restyles the spans that use it.
	tokens.textHighlight = Color.rgba(1.0, 0.8, 0.0, 0.5);
	ui.submit(KeyedRoot("styled", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("check 12");
	marks = root.children[2].textRuns;
	if (marks == null || marks.paint[0].paint.mark != Color.rgba(1.0, 0.8, 0.0, 0.5)) return Expect.fail("check 13");

	// An application rule styles the spans of its class.
	var sheet = StyleSheet("Spans");
	sheet.rule(StyleSelector.widget(Text.SpanKind).className(unstyled), [StyleValue.fontSize(30.0)]);
	ui.buildContext.setStyleSheet(sheet);
	ui.submit(KeyedRoot("styled", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("check 14");
	var restyled = root.children[1].textRuns;
	if (restyled == null || shapingOf(restyled) != "0-3:16/400,3-8:30/400,8-13:16/400") return Expect.fail("check 15");

	// A live text's spans follow its value without a build.
	page.live.value = 7;
	ui.submit(KeyedRoot("styled", build), frame);
	root = ui.root;
	if (root == null) return Expect.fail("check 16");
	var counted = root.children[3];
	var liveRuns = counted.textRuns;
	if (counted.text != "count 7" || liveRuns == null || shapingOf(liveRuns) != "0-6:16/400,6-7:16/700")
		return Expect.fail("check 17");
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 18");

	// Over the same text, new paint runs and new shaping runs both reach the retained layout.
	page.mark.value = "this";
	ui.submit(KeyedRoot("styled", build), frame);
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 19");
	page.emphasis.value = true;
	ui.submit(KeyedRoot("styled", build), frame);
	root = ui.root;
	var restyledRuns = root == null ? null : root.children[4].textRuns;
	if (restyledRuns == null || restyledRuns.shaping[1].style.fontStyle != FontStyle.Italic)
		return Expect.fail("check 20");
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 21");
}
#end

import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.layout.TextMeasure;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;

private class WeightsPage implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot
		return new Column([
			new Keyed("heading", new Text("Weights", null, null, null, TextRole.Heading)),
			new Keyed("body", new Text("Weights")),
			new Keyed("italic", new Text("Weights", null, null, TextStyleOverride.text(null, null, null, null, null,
				FontStyle.Italic))),
			new Keyed("bold", new Text("Weights", null, null, TextStyleOverride.text(null, null, null, null,
				FontWeight.Bold)))
		]).build(context);
}

function weightOf(node:RenderNode):FontWeight return node.textStyle.fontWeight;

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/** Weights and slants come from the cascade, a theme token and local overrides, and select real faces. */
@:test function weightsAndStyles():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	fonts.add(TestFiles.BOLD_FONT);
	fonts.add(TestFiles.ITALIC_FONT);
	defer fonts.dispose();
	var session = LayoutSession.create();
	var ui = new UiContext(session, fonts);
	var frame = new LayoutFrame(400, 300);
	var page = new WeightsPage();
	function build():View return page;
	ui.submit(new KeyedRoot("weights", build), frame);
	var root = ui.root;
	if (root == null) return Expect.fail("check 1");
	var heading = root.children[0], body = root.children[1], italic = root.children[2], bold = root.children[3];
	// Headings take their weight from the theme's token; body text stays regular and upright.
	if (weightOf(heading) != ui.buildContext.theme.tokens.headingFontWeight
		|| weightOf(heading) != FontWeight.SemiBold) {
		return Expect.fail("check 2");
	}
	if (weightOf(body) != FontWeight.Regular || body.textStyle.fontStyle != FontStyle.Normal)
		return Expect.fail("check 3");
	if (italic.textStyle.fontStyle != FontStyle.Italic || weightOf(bold) != FontWeight.Bold)
		return Expect.fail("check 4");

	// A rule's weight is inherited by the text under it.
	var sheet = new StyleSheet("Weights");
	sheet.rule(StyleSelector.widget(Text.Kind), [StyleValue.fontWeight(FontWeight.Medium)]);
	ui.buildContext.setStyleSheet(sheet);
	ui.submit(new KeyedRoot("weights", build), frame);
	root = ui.root;
	if (root == null || weightOf(root.children[1]) != FontWeight.Medium) return Expect.fail("check 5");

	// Changing the token restyles headings, once no application rule sets every text's weight.
	ui.buildContext.setStyleSheet(new StyleSheet("Empty"));
	ui.buildContext.theme.tokens.headingFontWeight = FontWeight.Black;
	ui.submit(new KeyedRoot("weights", build), frame);
	root = ui.root;
	if (root == null || weightOf(root.children[0]) != FontWeight.Black) return Expect.fail("check 6");
	if (ui.verifyRetention(frame) != null) return Expect.fail("check 7");

	// The faces are real: bold and italic measure differently from regular, and a weight between the faces takes
	// the nearest.
	var measure = new TextMeasure(), paragraph = new ParagraphStyle(TextWrap.None);
	function width(style:TextStyle):Float {
		session.measureText("Weights and styles", 0.0, style, paragraph, measure);
		return measure.width;
	}
	var regular = width(new TextStyle(16.0));
	var boldWidth = width(new TextStyle(16.0, FontFamily.Default, 0.0, FontWeight.Bold));
	var italicWidth = width(new TextStyle(16.0, FontFamily.Default, 0.0, FontWeight.Regular, FontStyle.Italic));
	if (!(boldWidth > regular) || italicWidth == regular) return Expect.fail("check 8");
	if (width(new TextStyle(16.0, FontFamily.Default, 0.0, new FontWeight(680))) != boldWidth)
		return Expect.fail("check 9");
	ui.dispose();
}
#end

/** Weights outside 100 to 900 are refused where they are made. */
@:test function weightRange():Void {
	var refused = 0;
	for (value in [0, 99, 901]) {
		try {
			new FontWeight(value);
		} catch (_:Exception) {
			refused++;
		}
	}
	if (refused != 3 || FontWeight.Bold.value != 700 || new FontWeight(550).value != 550)
		return Expect.fail("check 1");
}

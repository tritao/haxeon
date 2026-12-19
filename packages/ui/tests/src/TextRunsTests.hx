import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutTransaction;
import haxeon.ui.TextRuns;
import haxeon.ui.TextStyle;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.TextTruncation;
import haxeon.ui.LayoutStyle.LayoutDirection;
import std.test.Expect;

final regular = TextStyle(16.0);
final large = TextStyle(32.0);
/** Paints nothing over the layout's own color. */
final plain = TextPaint();

final underline = TextPaintRun(2, 6, TextPaint(null, TextDecorationLine.Underline));

/** Two shaping runs over ten characters, regular then large, and an underline across their boundary. */
function tenCharacterRuns():TextRuns
	return TextRuns([TextShapingRun(0, 4, regular), TextShapingRun(4, 10, large)], [underline]);

function shapingRange(runs:TextRuns, index:Int):String {
	var run = runs.shaping[index];
	return run.start + "-" + run.end + (run.style == large ? "L" : "R");
}

/** Truncation cuts runs with the text: each keeps its style up to the ellipsis, which takes the one it follows. */
@:test function runsCutWithTheirText():Void {
	var runs = tenCharacterRuns();
	// "abcde…ij": five characters, the ellipsis, and the last two.
	var cut = runs.cut(5, 8, 10);
	var shaped = [for (index in 0...cut.shaping.length) shapingRange(cut, index)].join(",");
	if (shaped != "0-4R,4-5L,5-6L,6-8L") return Expect.fail("check 1: " + shaped);
	// The underline the ellipsis follows goes on over it; nothing of it is left after the cut.
	if (cut.paint.length != 1 || cut.paint[0].start != 2 || cut.paint[0].end != 6) return Expect.fail("check 2");
	// An ellipsis that follows nothing takes the style of what comes after it.
	var leading = runs.cut(0, 7, 10);
	if (shapingRange(leading, 0) != "0-1L" || leading.shaping.length != 2 || leading.paint.length != 0)
		return Expect.fail("check 3");
	// A cut inside the first run keeps it, and the suffix's paint moves with it.
	var early = TextRuns([TextShapingRun(0, 10, regular)],
		[TextPaintRun(8, 10, TextPaint.colored(Color.rgba(1, 0, 0)))]);
	var middle = early.cut(2, 7, 10);
	if (middle.shaping.length != 3 || middle.paint.length != 1 || middle.paint[0].start != 4
		|| middle.paint[0].end != 6) return Expect.fail("check 4");
	var emptied = runs.emptied();
	if (emptied.shaping.length != 1 || emptied.shaping[0].end != 0 || emptied.paint.length != 0)
		return Expect.fail("check 5");
}

/** Runs compare by value, and in halves: shaping alone, or paint alone. */
@:test function runsCompareByValue():Void {
	var runs = tenCharacterRuns(), again = tenCharacterRuns();
	if (!TextRuns.same(runs, again) || TextRuns.same(runs, null) || !TextRuns.same(null, null))
		return Expect.fail("check 1");
	var repainted = TextRuns(runs.shaping,
		[TextPaintRun(2, 6, TextPaint(null, TextDecorationLine.Strikethrough))]);
	if (!TextRuns.sameShaping(runs, repainted) || TextRuns.samePaint(runs, repainted)) return Expect.fail("check 2");
	// Paint alone shapes as plain text does.
	if (!TextRuns.sameShaping(TextRuns(null, [underline]), null)) return Expect.fail("check 3");
	if (runs.fingerprint() != again.fingerprint()) return Expect.fail("check 4");
	var refused = 0;
	for (make in [
		() -> TextRuns([TextShapingRun(0, 4, regular), TextShapingRun(5, 10, large)]),
		() -> TextRuns([TextShapingRun(1, 4, regular)]),
		() -> TextRuns(null, [TextPaintRun(4, 6, plain), TextPaintRun(2, 5, plain)])
	]) {
		try {
			make();
		} catch (_:Exception) {
			refused++;
		}
	}
	if (refused != 3) return Expect.fail("check 5");
	// A node's runs must cover its text, and its paint lie within it.
	var node = RenderNode.textNode(1, "short");
	node.textRuns = runs;
	if (!rejects(node)) return Expect.fail("check 6");
	node.textRuns = TextRuns(null, [TextPaintRun(2, 9, plain)]);
	if (!rejects(node)) return Expect.fail("check 7");
	node.textRuns = TextRuns([TextShapingRun(0, 5, large)], [TextPaintRun(2, 5, plain)]);
	if (rejects(node)) return Expect.fail("check 8");
}

function rejects(node:RenderNode):Bool {
	try {
		LayoutTransaction.check(node);
		return false;
	} catch (_:Exception) {
		return true;
	}
}

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/**
 * A text node's runs reach layout and NativeKit: a larger run makes the node taller, a change of paint alone measures
 * nothing, truncation cuts the runs with the text, and every retained solve equals a full one.
 */
@:test function runsLayOutAndTruncate():Void {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	defer fonts.dispose();
	var session = LayoutSession.create();
	session.setFonts(fonts);
	session.verifyLayout = true;
	defer session.dispose();
	var root = RenderNode.box(1);
	var rootStyle = root.style;
	rootStyle.width = LayoutAxis.fixed(400);
	rootStyle.height = LayoutAxis.fixed(200);
	rootStyle.direction = LayoutDirection.TopToBottom;
	root.style = rootStyle;
	var text = "Plain and large";
	var label = RenderNode.textNode(2, text);
	var cutStyle = LayoutStyle();
	cutStyle.width = LayoutAxis.fixed(70);
	var cut = RenderNode.textNode(3, text, cutStyle);
	cut.truncation = TextTruncation.End;
	root.add(label);
	root.add(cut);
	var frame = LayoutFrame(400, 200);
	session.submit(root, frame);
	var plainHeight = session.item(label).height;

	var sized = TextRuns([TextShapingRun(0, 10, regular), TextShapingRun(10, 15, large)]);
	label.textRuns = sized;
	cut.textRuns = sized;
	session.submit(root, frame, true);
	if (!(session.item(label).height > plainHeight)) return Expect.fail("check 1");
	var resolved = cut.resolved;
	var shown = resolved == null ? null : resolved.shownText;
	if (shown == null || !shown.endsWith("…")) return Expect.fail("check 2");

	// Paint alone lays nothing out again and measures nothing.
	var measured = session.textMeasurements;
	var painted = TextRuns(sized.shaping,
		[TextPaintRun(0, 15, TextPaint(null, TextDecorationLine.Underline, null,
		Color.rgba(1.0, 1.0, 0.0)))]);
	label.textRuns = painted;
	cut.textRuns = painted;
	session.submit(root, frame, true);
	if (session.textMeasurements != measured) return Expect.fail("check 3: " + (session.textMeasurements - measured));
	session.verifyTree(root);

	// Back to plain text, as it was.
	label.textRuns = null;
	cut.textRuns = null;
	session.submit(root, frame, true);
	if (session.item(label).height != plainHeight) return Expect.fail("check 4");
	session.verifyTree(root);
}
#end

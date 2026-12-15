import haxeon.ui.FontCollection;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutTransaction;
import haxeon.ui.TextStyle;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.WidgetId;
function main():Int {
	var fonts = [FontFamily.Default, FontFamily.Emoji, FontFamily.Monospace];
	var fontCodes = [0, 1, 4];
	for (i in 0...fonts.length)
		if (fonts[i].rawValue != fontCodes[i]) return 1;
	var alignments = [TextAlignment.Start, TextAlignment.Center, TextAlignment.End];
	for (i in 0...alignments.length)
		if (alignments[i].rawValue != i) return 2;
	var wraps = [TextWrap.None, TextWrap.Word, TextWrap.WordCharacter];
	for (i in 0...wraps.length)
		if (wraps[i].rawValue != i) return 3;
	var directions = [TextDirection.Auto, TextDirection.Ltr, TextDirection.Rtl];
	for (i in 0...directions.length) {
		var native = directions[i];
		if (native.rawValue != i || native != directions[i]) return 3;
	}
	var node = new RenderNode(new WidgetId(1)) {
		textStyle = new TextStyle(16, FontFamily.Monospace),
		paragraphStyle = new ParagraphStyle(TextWrap.WordCharacter, TextAlignment.Center, null, TextDirection.Rtl)
	};
	// What the node's record carries: the codes of its resolved text styles.
	LayoutTransaction.check(node);
	var text = node.textStyle, paragraph = node.paragraphStyle;
	if (text.font.rawValue != 4 || paragraph.wrap.rawValue != 2 || paragraph.alignment.rawValue != 1
		|| paragraph.direction.rawValue != 2) return 4;
	return 42;
}

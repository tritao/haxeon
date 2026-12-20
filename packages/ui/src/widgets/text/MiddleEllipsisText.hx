package haxeon.ui.widgets.text;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.StyledText;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;

/**
 * Fits a single-line label with an ellipsis, preserving both ends by default or only the prefix. Layout cuts the text at
 * the width it gives the label (`RenderNode.truncation`); its accessible label stays the whole text.
 */
class MiddleEllipsisText implements View {
	static final SlotKey = haxeon.ui.core.Key("middle-ellipsis-text");


	/** The full text, with its spans. */
	public final value:StyledText;

	/** Whether the ellipsis goes in the middle, keeping both ends, or at the end, keeping the start. */
	public final middle:Bool;

	/** Changes to the inherited text style. */
	public final textStyle:Null<TextStyleOverride>;

	/** Whether the last layout had to shorten the text. */
	public var truncated:Bool {
		get {
			var built = node;
			var resolved = built == null ? null : built.resolved;
			return resolved != null && resolved.shownText != null;
		}
	}

	var node:Null<RenderNode> = null;

	/** A single line showing `value`, shortened with an ellipsis when it does not fit. */
	public function new(value:StyledText, middle:Bool = true, ?textStyle:TextStyleOverride) {
		this.value = value;
		this.middle = middle;
		this.textStyle = textStyle;
	}


	public function build(context:BuildContext):ViewRoot return makeNode(context);

	/** The text node itself, for a widget that shows it as its own text, as an unfocused text field does. */
	public function makeNode(context:BuildContext):RenderNode {
		return context.withSlot(SlotKey, () -> {
			var style = LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true};
			var labelOverride = TextStyleOverride.combine(textStyle, TextStyleOverride.paragraph(TextWrap.None));
			var built = Text(value, style, null, labelOverride).makeNode(context);
			built.truncation = middle ? TextTruncation.Middle : TextTruncation.End;
			var described = built.semantics;
			if (described != null) built.semantics = described.with(label: value.text);
			node = built;
			return built;
		});
	}
}

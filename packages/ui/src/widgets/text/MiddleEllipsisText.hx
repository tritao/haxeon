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
 * the width it gives the label (`RenderNode.truncation`), and its node's `resolved.shownText` is then the text shown; its
 * accessible label stays the whole text. A tooltip with `onlyWhenTruncated` gives the whole text when it is cut.
 */
struct MiddleEllipsisText implements View implements Equatable {
	static final SlotKey = Key("middle-ellipsis-text");
	static final EllipsisStyle = LayoutStyle {width = LayoutAxis.grow(), clipHorizontal = true};
	static final NoWrapParagraph = TextStyleOverride.paragraph(TextWrap.None);

	/** The full text, with its spans. */
	public final value:StyledText;

	/** Whether the ellipsis goes in the middle, keeping both ends, or at the end, keeping the start. */
	public final middle:Bool;

	/** Changes to the inherited text style. */
	public final textStyle:Null<TextStyleOverride>;

	/** A single line showing `value`, shortened with an ellipsis when it does not fit. */
	public function new(value:StyledText, middle:Bool = true, ?textStyle:TextStyleOverride) {
		this.value = value;
		this.middle = middle;
		this.textStyle = textStyle;
	}

	public function build(context:BuildContext):ViewRoot return makeNode(context);

	/** The text node itself, for a widget that shows it as its own text, as an unfocused text field does. */
	public function makeNode(context:BuildContext):RenderNode
		return makeEllipsisNode(context, value, middle, textStyle);

	/** Builds the truncated single-line text node directly without boxing a temporary `Text` or slot closure. */
	internal static function makeEllipsisNode(context:BuildContext, value:StyledText, middle:Bool,
			textStyle:Null<TextStyleOverride>):RenderNode {
		var previousSlot = context.slot;
		context.slot = previousSlot.child(SlotKey);
		defer context.slot = previousSlot;
		var labelOverride = textStyle == null ? NoWrapParagraph
			: TextStyleOverride.combine(textStyle, NoWrapParagraph);
		var built = Text.makeNodeDirect(context, value, EllipsisStyle, haxeon.ui.theme.TextRole.Body, null,
			labelOverride, false, null);
		built.truncation = middle ? TextTruncation.Middle : TextTruncation.End;
		var described = built.semantics;
		if (described != null) built.semantics = described.with(label: value.text);
		return built;
	}
}

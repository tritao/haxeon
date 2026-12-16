package haxeon.ui.widgets.text;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.TextRole;

/** Text view backed by the NativeUI/Skribidi text layout primitive. */
class Text implements View {
	/** The style type of Text's nodes, "text". */
	public static final WidgetType = new StyleType("text");

	static final identity = new StyleIdentity(WidgetType);

	/** The text shown. */
	public final value:String;

	/** The text's box. */
	public final style:LayoutStyle;

	/** The text color; the role's when null. */
	public final color:Null<Color>;

	/** Changes to the inherited text style. */
	public final textStyle:Null<TextStyleOverride>;

	/** The theme text role it takes its typography from, such as body or heading. */
	public final role:TextRole;

	/** Text showing `value`, in the theme's body style unless `role` or `textStyle` say otherwise. */
	public function new(value:String, ?style:LayoutStyle, ?color:Color, ?textStyle:TextStyleOverride, ?role:TextRole) {
		this.value = value == null ? "" : value;
		this.style = style == null ? new LayoutStyle() : style;
		this.color = color;
		this.textStyle = textStyle;
		this.role = role == null ? TextRole.Body : role;
	}

	public function body(context:BuildContext):ViewRoot return makeNode(context);

	/** The text node itself, for a widget that composes text into a node of its own, as highlighted or shortened text does. */
	public function makeNode(context:BuildContext):RenderNode {
		var id = context.rootId("text");
		var computed = context.resolveStyledLocal(id, identity, style, StyleState.empty(), color);
		var node = createNode(context, id, computed.toNodeStyle());
		context.applyStyledFlags(node, identity, computed);
		node.text = value;
		var baseText:TextStyle;
		var baseParagraph:ParagraphStyle;
		var baseColor:Color;
		var isRoleOverride = role != null && role != TextRole.Body;
		if (isRoleOverride) {
			var roleStyle = context.theme.textRole(role);
			baseText = roleStyle.textStyle;
			baseParagraph = roleStyle.paragraphStyle;
			baseColor = roleStyle.color;
		} else {
			var inherited = context.currentTextStyle();
			baseText = inherited.textStyle;
			baseParagraph = inherited.paragraphStyle;
			baseColor = inherited.textColor;
		}
		var styleOverride = textStyle;
		var fontSource = styleOverride == null
			|| styleOverride.fontSize == null ? computed.source(StyleProperty.FontSize) : null;
		var letterSource = styleOverride == null
			|| styleOverride.letterSpacing == null ? computed.source(StyleProperty.LetterSpacing) : null;
		var colorSource = color == null ? computed.source(StyleProperty.TextColor) : null;
		var computedFontSize:Null<Float> = fontSource != null
			&& fontSource.layer != "framework" ? computed.getNumber(StyleProperty.FontSize) : null;
		var computedLetterSpacing:Null<Float> = letterSource != null
			&& letterSource.layer != "framework" ? computed.getNumber(StyleProperty.LetterSpacing) : null;
		var computedColor:Null<Color> = colorSource != null
			&& colorSource.layer != "framework" ? computed.getColor(StyleProperty.TextColor) : null;

		var overrideFont = styleOverride != null ? styleOverride.font : null;
		var overrideFontSize:Null<Float> = styleOverride != null
			&& styleOverride.fontSize != null ? styleOverride.fontSize : computedFontSize;
		var overrideLetterSpacing:Null<Float> = styleOverride != null
			&& styleOverride.letterSpacing != null ? styleOverride.letterSpacing : computedLetterSpacing;
		var finalText = overrideFont == null && overrideFontSize == null && overrideLetterSpacing == null ? baseText
			: new TextStyle(overrideFontSize == null ? baseText.fontSize : overrideFontSize,
			overrideFont == null ? baseText.font : overrideFont,
			overrideLetterSpacing == null ? baseText.letterSpacing : overrideLetterSpacing);

		var needsRoleLineHeight = isRoleOverride && baseParagraph.lineHeight == null;
		var hasParagraphOverride = needsRoleLineHeight
			|| (styleOverride != null && (styleOverride.wrap != null || styleOverride.alignment != null
			|| styleOverride.lineHeight != null || styleOverride.direction != null || styleOverride.tabWidth != null));
		var finalParagraph = !hasParagraphOverride ? baseParagraph
			: new ParagraphStyle(styleOverride == null
			|| styleOverride.wrap == null ? baseParagraph.wrap : styleOverride.wrap,
			styleOverride == null
			|| styleOverride.alignment == null ? baseParagraph.alignment : styleOverride.alignment,
			styleOverride != null && styleOverride.lineHeight != null ? styleOverride.lineHeight
			: (needsRoleLineHeight ? 0.0 : baseParagraph.lineHeight),
			styleOverride == null
			|| styleOverride.direction == null ? baseParagraph.direction : styleOverride.direction,
			styleOverride == null || styleOverride.tabWidth == null ? baseParagraph.tabWidth : styleOverride.tabWidth);

		var finalColor:Color = if (color != null) color
			else if (computedColor != null) computedColor
			else if (styleOverride != null && styleOverride.color != null) styleOverride.color
			else baseColor;

		node.applyTextComponents(finalText, finalParagraph, finalColor);
		node.semantics = new Semantics(AccessibilityRole.Text, value);
		return node;
	}

	function createNode(context:BuildContext, id:WidgetId, style:NodeStyle):RenderNode
		return context.createResolvedNode(id, LayoutVisualKind.Text, style);
}

package haxeon.ui.widgets.text;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.core.RenderNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.StyleSheet.StyleRule;

/** Text view backed by the NativeUI/Skribidi text layout primitive. */
struct Text implements View implements Equatable {
	/** The style type of Text's nodes, "text". */
	public static final Kind = new StyleType("text");

	/** The class of text in `TextRole.Heading`. */
	public static final HeadingClass = new StyleClass("heading");

	/** The class of text in `TextRole.Label`. */
	public static final LabelClass = new StyleClass("label");

	/** The class of text in `TextRole.Caption`. */
	public static final CaptionClass = new StyleClass("caption");

	/** The class of text in `TextRole.Button`. */
	public static final ButtonLabelClass = new StyleClass("button-label");

	/**
	 * The theme's rules for the text roles, over its tokens. A role sets only what makes it the role; the rest, the
	 * color of headings and labels included, is inherited.
	 */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Kind, HeadingClass), [
			StyleValue.numberToken(StyleProperty.FontSize, \ThemeTokens.headingFontSize),
			StyleValue.fontWeightToken(\ThemeTokens.headingFontWeight),
			StyleValue.lineHeight(0.0)
		]),
		ThemeRules.rule(ThemeRules.select(Kind, LabelClass), [
			StyleValue.numberToken(StyleProperty.FontSize, \ThemeTokens.labelFontSize),
			StyleValue.textWrap(TextWrap.None),
			StyleValue.lineHeight(0.0)
		]),
		ThemeRules.rule(ThemeRules.select(Kind, CaptionClass), [
			StyleValue.numberToken(StyleProperty.FontSize, \ThemeTokens.captionFontSize),
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textSecondary),
			StyleValue.lineHeight(0.0)
		]),
		ThemeRules.rule(ThemeRules.select(Kind, ButtonLabelClass), [
			StyleValue.textWrap(TextWrap.None),
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textOnAccent),
			StyleValue.lineHeight(0.0)
		])
	];

	static final BodyIdentity = new StyleIdentity(Kind);
	static final HeadingIdentity = new StyleIdentity(Kind, null, [HeadingClass]);
	static final LabelIdentity = new StyleIdentity(Kind, null, [LabelClass]);
	static final CaptionIdentity = new StyleIdentity(Kind, null, [CaptionClass]);
	static final ButtonLabelIdentity = new StyleIdentity(Kind, null, [ButtonLabelClass]);

	static final RoleTargets:Array<StyleTarget> = [
		new StyleTarget(Kind),
		new StyleTarget(Kind, null, [HeadingClass]),
		new StyleTarget(Kind, null, [LabelClass]),
		new StyleTarget(Kind, null, [CaptionClass]),
		new StyleTarget(Kind, null, [ButtonLabelClass])
	];

	/** The style target of text in `role`, for a widget that measures text before it builds it. */
	public static function roleTarget(role:TextRole):StyleTarget
		return RoleTargets[switch role {
			case TextRole.Body: 0;
			case TextRole.Heading: 1;
			case TextRole.Label: 2;
			case TextRole.Caption: 3;
			case TextRole.Button: 4;
		}];

	/** The style identity of text in `role`, for a widget that makes a text node of its own. */
	public static function roleIdentity(role:TextRole):StyleIdentity
		return switch role {
			case TextRole.Body: BodyIdentity;
			case TextRole.Heading: HeadingIdentity;
			case TextRole.Label: LabelIdentity;
			case TextRole.Caption: CaptionIdentity;
			case TextRole.Button: ButtonLabelIdentity;
		};

	/**
	 * Gives `node`, made by `context` as text in `role`, the text style it inherits, from `parent` when given, with
	 * `textStyle` over it, and its color: `color`, `textStyle`'s, or the cascade's, in that order.
	 */
	public static function styleText(context:BuildContext, node:RenderNode, role:TextRole,
			?textStyle:TextStyleOverride, ?color:Color, ?parent:ComputedStyle):RenderNode {
		var local = color != null ? color : (textStyle != null ? textStyle.color : null);
		var identity = roleIdentity(role);
		var computed = parent != null ? context.resolveStyledUnder(parent, node.id, identity, null, null, local)
			: context.resolveStyled(node.id, identity, null, null, local);
		return applyText(node, computed, textStyle);
	}

	static function applyText(node:RenderNode, computed:ComputedStyle, textStyle:Null<TextStyleOverride>):RenderNode {
		var text = computed.textStyle(), paragraph = computed.paragraphStyle();
		if (textStyle != null) {
			text = textStyle.applyText(text);
			paragraph = textStyle.applyParagraph(paragraph);
		}
		return node.applyTextComponents(text, paragraph, computed.getColor(StyleProperty.TextColor));
	}

	/** The text shown. */
	public final value:String;

	/** The text's box. */
	public final style:LayoutStyle;

	/** The text color; the inherited or the role's when null. */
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

	public function build(context:BuildContext):ViewRoot return makeNode(context);

	/** The text node itself, for a widget that composes text into a node of its own, as highlighted or shortened text does. */
	public function makeNode(context:BuildContext):RenderNode
		return makeNodeOf(context, false);

	/** The text node of a `LiveText`, which its binding writes the text of without a build. */
	internal function makeLiveNode(context:BuildContext):RenderNode
		return makeNodeOf(context, true);

	function makeNodeOf(context:BuildContext, live:Bool):RenderNode {
		var id = context.rootId("text");
		var identity = roleIdentity(role);
		var local = color != null ? color : (textStyle != null ? textStyle.color : null);
		var computed = context.resolveStyledLocal(id, identity, style, StyleState.empty(), local);
		var nodeStyle = computed.toNodeStyle();
		var node = live ? context.createLiveTextNode(id, nodeStyle, value)
			: context.createResolvedNode(id, LayoutVisualKind.Text, nodeStyle);
		context.applyStyledFlags(node, identity, computed);
		node.text = value;
		applyText(node, computed, textStyle);
		node.semantics = new Semantics(AccessibilityRole.Text, value);
		return node;
	}
}

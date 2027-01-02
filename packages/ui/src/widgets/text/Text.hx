package haxeon.ui.widgets.text;
import haxeon.ui.core.Handler;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.StyledText;
import haxeon.ui.core.LiveTextBinding.LiveTextNode;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.icons.IconData;
import haxeon.ui.icons.IconName;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.text.SelectionArea.SelectionAreaParticipant;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.StyleSheet.StyleRule;

/** Text view backed by the NativeUI/Skribidi text layout primitive. */
struct Text implements View implements Equatable {
	/** The style type of Text's nodes, "text". */
	public static final Kind = StyleType("text");

	/** The class of text in `TextRole.Heading`. */
	public static final HeadingClass = StyleClass("heading");

	/** The class of text in `TextRole.Label`. */
	public static final LabelClass = StyleClass("label");

	/** The class of text in `TextRole.Caption`. */
	public static final CaptionClass = StyleClass("caption");

	/** The class of text in `TextRole.Button`. */
	public static final ButtonLabelClass = StyleClass("button-label");

	/** The style type a span of styled text resolves as, under its paragraph's style. */
	public static final SpanKind = StyleType.TextSpan;

	/** The class of a span of strong text: the theme makes it bold. */
	public static final StrongClass = StyleClass("strong");

	/** The class of a span of emphasized text: the theme slants it. */
	public static final EmphasisClass = StyleClass("emphasis");

	/** The class of a span of code in running text: the theme sets it in the monospace font, on a mark. */
	public static final CodeClass = StyleClass("code");

	/** The class of a span a search found: the theme marks it. */
	public static final MarkClass = StyleClass("mark");

	/**
	 * The class of a link's span (`StyledText.link`): the theme gives it the accent color and an underline, and marks it
	 * while it is focused. Its rules may select on the link's hovered, pressed and focused states.
	 */
	public static final LinkClass = StyledText.LinkClass;

	/**
	 * The theme's rules for the text roles, over its tokens. A role sets only what makes it the role; the rest, the
	 * color of headings and labels included, is inherited.
	 */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Kind, HeadingClass), [
			StyleValue.lengthToken(StyleProperty.FontSize, \ThemeTokens.headingFontSize),
			StyleValue.fontWeightToken(\ThemeTokens.headingFontWeight),
			StyleValue.lineHeight(0.0)
		]),
		ThemeRules.rule(ThemeRules.select(Kind, LabelClass), [
			StyleValue.lengthToken(StyleProperty.FontSize, \ThemeTokens.labelFontSize),
			StyleValue.textWrap(TextWrap.None),
			StyleValue.lineHeight(0.0)
		]),
		ThemeRules.rule(ThemeRules.select(Kind, CaptionClass), [
			StyleValue.lengthToken(StyleProperty.FontSize, \ThemeTokens.captionFontSize),
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textSecondary),
			StyleValue.lineHeight(0.0)
		]),
		ThemeRules.rule(ThemeRules.select(Kind, ButtonLabelClass), [
			StyleValue.textWrap(TextWrap.None),
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textOnAccent),
			StyleValue.lineHeight(0.0)
		]),
		ThemeRules.rule(ThemeRules.select(SpanKind, StrongClass),
			[StyleValue.fontWeightToken(\ThemeTokens.strongFontWeight)]),
		ThemeRules.rule(ThemeRules.select(SpanKind, EmphasisClass), [StyleValue.fontStyle(FontStyle.Italic)]),
		ThemeRules.rule(ThemeRules.select(SpanKind, CodeClass), [
			StyleValue.font(FontFamily.Monospace),
			StyleValue.colorToken(StyleProperty.TextMark, \ThemeTokens.codeBackground)
		]),
		ThemeRules.rule(ThemeRules.select(SpanKind, MarkClass), [
			StyleValue.colorToken(StyleProperty.TextMark, \ThemeTokens.textHighlight)
		]),
		ThemeRules.rule(ThemeRules.select(SpanKind, LinkClass), [
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.accent),
			StyleValue.textDecorationLine(TextDecorationLine.Underline)
		]),
		ThemeRules.rule(ThemeRules.select(SpanKind, LinkClass, StyleState.Hovered),
			[StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.accentHover)]),
		ThemeRules.rule(ThemeRules.select(SpanKind, LinkClass, StyleState.Pressed),
			[StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.accentPressed)]),
		ThemeRules.rule(ThemeRules.select(SpanKind, LinkClass, StyleState.FocusVisible),
			[StyleValue.colorToken(StyleProperty.TextMark, \ThemeTokens.textHighlight)])
	];

	/** A link's or an inline icon's node, which layout lays over its span (`RenderNode.setTextRange`). */
	static final SpanNodeStyle = LayoutStyle {positioning = LayoutPositioning.Absolute};

	static final BodyIdentity = StyleIdentity(Kind);
	static final HeadingIdentity = StyleIdentity(Kind, null, [HeadingClass]);
	static final LabelIdentity = StyleIdentity(Kind, null, [LabelClass]);
	static final CaptionIdentity = StyleIdentity(Kind, null, [CaptionClass]);
	static final ButtonLabelIdentity = StyleIdentity(Kind, null, [ButtonLabelClass]);

	static final RoleTargets:Array<StyleTarget> = [
		StyleTarget(Kind),
		StyleTarget(Kind, null, [HeadingClass]),
		StyleTarget(Kind, null, [LabelClass]),
		StyleTarget(Kind, null, [CaptionClass]),
		StyleTarget(Kind, null, [ButtonLabelClass])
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
		var local = color ?? (textStyle != null ? textStyle.color : null);
		var identity = roleIdentity(role);
		var computed = parent != null ? context.resolveStyledUnder(parent, node.id, identity, null, null, local)
			: context.resolveStyled(node.id, identity, null, null, local);
		return applyText(context, node, computed, textStyle);
	}

	static function applyText(context:BuildContext, node:RenderNode, computed:ComputedStyle,
			textStyle:Null<TextStyleOverride>):RenderNode {
		var text = computed.textStyle(), paragraph = computed.paragraphStyle();
		if (textStyle != null) {
			var rootSize = context.rootSize();
			text = textStyle.applyText(text, rootSize);
			paragraph = textStyle.applyParagraph(paragraph, text.fontSize, rootSize);
		}
		return node.applyTextComponents(text, paragraph, computed.getColor(StyleProperty.TextColor));
	}

	/**
	 * What styles the spans of `node`, a text node `context` styled as `computed`: its spans resolve under that style and
	 * shape and paint apart from the node's own text style and color.
	 */
	internal static function spanRuns(context:BuildContext, node:RenderNode, computed:ComputedStyle):TextSpanRuns
		return TextSpanRuns(context, computed, node.textStyle, node.textColor);

	static final DefaultStyle:LayoutStyle = LayoutStyle();

	/** The text shown, with its spans. */
	public final value:StyledText;

	final styleBox:Null<TextLayoutBox>;

	/** The text's box, or the default layout style when none was given. */
	public function layoutStyle():LayoutStyle
		return styleBox == null ? DefaultStyle : styleBox.value;

	/** The text color; the inherited or the role's when null. */
	public final color:Null<Color>;

	/** Changes to the inherited text style. */
	public final textStyle:Null<TextStyleOverride>;

	/** The theme text role it takes its typography from, such as body or heading. */
	public final role:TextRole;

	/**
	 * Called with a link's target when the user activates one of its links (`StyledText.link`). Text is built anew with
	 * the body that describes it, so its links call the callback it was described with, and it compares by identity: a
	 * kept body that holds text holds that text's callback.
	 */
	public final onLink:Null<Handler<(String) -> Void>>;

	/**
	 * Whether the user can focus, drag-select, double/triple-click select, and copy (`Ctrl+C` / `Cmd+C`) the text.
	 * When false (the default), `Text` stays a stateless non-focusable view with zero selection overhead.
	 */
	public final selectable:Bool;

	/**
	 * Text showing `value`, in the theme's body style unless `role` or `textStyle` say otherwise; its spans take their
	 * style from their classes over it. Activating one of its links calls `onLink` with the link's target. Set
	 * `selectable` to true to allow pointer/keyboard selection and clipboard copy.
	 */
	public function new(value:StyledText, ?style:LayoutStyle, ?color:Color, ?textStyle:TextStyleOverride,
			?role:TextRole, ?onLink:(String) -> Void, selectable:Bool = false) {
		this.value = value;
		this.styleBox = (style == null || style == DefaultStyle) ? null : TextLayoutBox(style);
		this.color = color;
		this.textStyle = textStyle;
		this.role = role ?? TextRole.Body;
		this.onLink = onLink == null ? null : Handler(onLink);
		this.selectable = selectable;
	}

	/** Value equality across text, optional layout style, typography, role, link handler, and selectability. */
	public function equals(other:Text):Bool {
		if (selectable != other.selectable || role != other.role) return false;
		if (!value.equals(other.value)) return false;
		if (color != other.color) return false;
		if (textStyle != other.textStyle) return false;
		if (onLink != other.onLink) return false;
		var left = styleBox, right = other.styleBox;
		return left == right || (left != null && right != null && left.value == right.value);
	}

	public function build(context:BuildContext):ViewRoot {
		if (context.selectionScope != null) return context.build(SelectionAreaParticipant(this));
		if (selectable) return context.build(SelectableText(this));
		final link = onLink;
		if (link == null) return makeNodeOf(context, false, null);
		final handler:Handler<(String) -> Void> = link;
		return makeNodeOf(context, false, target -> handler.call(target));
	}

	/**
	 * The text node itself, for a widget that composes text into a node of its own, as highlighted or shortened text
	 * does. Its links call `activate` with their targets.
	 */
	public function makeNode(context:BuildContext, ?activate:(String) -> Void):RenderNode
		return makeNodeOf(context, false, activate);

	/** The text node of a `LiveText`, which its binding writes the text of without a build. */
	internal function makeLiveNode(context:BuildContext):RenderNode
		return makeNodeOf(context, true, null);

	/** Builds the underlying text render node for `SelectableText` with link activation wired. */
	internal function makeSelectableNode(context:BuildContext, activate:Null<(String) -> Void>):RenderNode
		return makeNodeOf(context, false, activate);

	function makeNodeOf(context:BuildContext, live:Bool, activate:Null<(String) -> Void>):RenderNode
		return makeNodeDirect(context, value, styleBox?.value, role, color, textStyle, live, activate);

	/** Builds a text render node directly from field values without boxing a temporary `Text` view struct. */
	internal static function makeNodeDirect(context:BuildContext, value:StyledText, style:Null<LayoutStyle>,
			role:TextRole, color:Null<Color>, textStyle:Null<TextStyleOverride>, live:Bool,
			activate:Null<(String) -> Void>):RenderNode {
		var id = context.rootId("text");
		var identity = roleIdentity(role);
		var local = color ?? (textStyle != null ? textStyle.color : null);
		var computed = style == null
			? context.resolveStyledNoLocal(id, identity, local)
			: context.resolveStyledLocal(id, identity, style, StyleState.empty(), local);
		var styleBox = computed.toNodeStyleBox();
		var node = live ? context.createLiveTextNodeFromBox(id, styleBox, value.text)
			: context.createResolvedNodeFromBox(id, LayoutVisualKind.Text, styleBox);
		context.applyStyledFlags(node, identity, computed);
		node.text = value.text;
		applyText(context, node, computed, textStyle);
		if (live) {
			var liveNode:LiveTextNode = cast node;
			liveNode.styleSpans(spanRuns(context, node, computed), value);
		} else if (!value.isPlain()) {
			var runs = spanRuns(context, node, computed);
			node.textRuns = runs.runs(value, linkNodesOf(context, node, value, activate));
			if (value.hasIcons()) addIconsOf(context, node, value, runs.iconColors);
		}
		node.semantics = Semantics(AccessibilityRole.Text, live ? value.text : value.spokenText());
		return node;
	}

	/**
	 * A child of `node` for each inline icon of the text, in order, laid over its character's box and painting the icon
	 * in `colors`' color for it. It takes no pointer, and assistive technology reads the icon's label in the paragraph.
	 */
	static function addIconsOf(context:BuildContext, node:RenderNode, value:StyledText, colors:Array<Color>):Void {
		var spans = value.spans;
		if (spans == null) return;
		var index = 0;
		for (span in spans) {
			var icon = span.icon;
			if (icon == null) continue;
			final name:IconName = icon;
			final color = colors[index];
			var iconNode = context.createNode(context.id('icon:${index}'), LayoutVisualKind.Custom, SpanNodeStyle);
			iconNode.setTextRange(span.start, span.end);
			iconNode.hitTestSelf = false;
			iconNode.onPaint((canvas, geometry:ResolvedLayoutItem) -> {
				if (geometry.width <= 0.0 || geometry.height <= 0.0) return;
				canvas.save();
				defer canvas.restore();
				canvas.scale(geometry.width / 24.0, geometry.height / 24.0);
				canvas.strokeTransient(IconData.build(name), color, 2.0, LineCap.Round, LineJoin.Round);
			});
			node.add(iconNode);
			index++;
		}
	}

	/**
	 * A child of `node` for each link of the text, in order, laid over its span: it takes the pointer over the span's
	 * glyphs, focus in text order, and activation, which calls `activate` with its target; assistive technology reads it
	 * as a link. Its states style its span. Null when the text has no links.
	 */
	static function linkNodesOf(context:BuildContext, node:RenderNode, value:StyledText,
			activate:Null<(String) -> Void>):Null<Array<RenderNode>> {
		var spans = value.spans;
		if (spans == null || !value.hasLinks()) return null;
		var links:Array<RenderNode> = [];
		for (span in spans) {
			var link = span.link;
			if (link == null) continue;
			final target:String = link;
			var linkNode = context.createNode(context.id('link:${links.length}'), LayoutVisualKind.Box,
				SpanNodeStyle);
			linkNode.setTextRange(span.start, span.end);
			linkNode.focusable = true;
			linkNode.cursor = CursorShape.Hand;
			linkNode.semantics = Semantics(AccessibilityRole.Link, value.spanText(span),
				actions: AccessibilityAction.Activate);
			if (activate != null) {
				final call:(String) -> Void = activate;
				linkNode.onActivate(_ -> call(target));
			}
			node.add(linkNode);
			links.push(linkNode);
		}
		return links;
	}
}

/** Heap holder for an optional local `LayoutStyle` on `Text`, keeping unstyled `Text` values compact. */
private class TextLayoutBox {
	public final value:LayoutStyle;

	public function new(value:LayoutStyle)
		this.value = value;
}

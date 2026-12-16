package haxeon.ui.widgets.controls;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;

/** Selectable radio option; use RadioGroup for exclusive selection and arrow keys. */
class Radio implements View {
	/** The style type of a radio button, "radio". */
	public static final WidgetType = new StyleType("radio");

	/** The style type of its ring, "radio-indicator". */
	public static final IndicatorType = new StyleType("radio-indicator");

	/** The style type of its dot, "radio-dot". */
	public static final DotType = new StyleType("radio-dot");

	/** The style type of its check mark, "radio-mark". */
	public static final MarkType = new StyleType("radio-mark");

	/** The theme's rules for radio buttons, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.textColor(WidgetType, \ThemeTokens.textPrimary),
		ThemeRules.textColor(WidgetType, \ThemeTokens.textDisabled, null, StyleState.Disabled),
		ThemeRules.background(IndicatorType, \ThemeTokens.borderStrong),
		ThemeRules.background(IndicatorType, \ThemeTokens.accent, null, StyleState.Selected),
		ThemeRules.background(IndicatorType, \ThemeTokens.border, null, StyleState.Disabled),
		ThemeRules.background(DotType, \ThemeTokens.surface),
		ThemeRules.clearBackground(MarkType),
		ThemeRules.background(MarkType, \ThemeTokens.accent, null, StyleState.Selected),
		ThemeRules.rule(ThemeRules.select(MarkType, null, StyleState.Selected).state(StyleState.Disabled), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.border)
		])
	];

	final key:Key;
	/** The text beside the button, and its accessible name. */
	public final label:String;

	/** What choosing this button selects: never empty. */
	public final value:String;

	/** Whether this is the chosen button of its group. */
	public final selected:Bool;

	/** Whether the button reacts to input. */
	public final enabled:Bool;

	/** The caller's style: the fields it assigns, over the theme's choice row (`ThemeTokens.choiceHeight`, `choicePadding`). */
	public final style:Null<LayoutStyle>;

	/** Called with `value` when the user chooses this button. */
	public final onSelect:String->Void;
	var hasSelectHandler:Bool;

	/**
	 * A single radio button; `RadioGroup` lays out a set of them and keeps one chosen. Throws when `value` is empty.
	 */
	public function new(key:String,
			label:String,
			value:String,
			selected:Bool = false,
			?onSelect:String->Void,
			?style:LayoutStyle,
			enabled:Bool = true) {
		if (value == null || value.isEmpty()) throw "Radio value must be non-empty";
		this.key = new Key(key);
		this.label = label == null ? "" : label;
		this.value = value;
		this.selected = selected;
		this.enabled = enabled;
		this.style = style;
		hasSelectHandler = onSelect != null;
		this.onSelect = onSelect == null ? _ -> {}
			: onSelect;
	}

	public function scopeKey():Null<String> return key.rawValue;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is Radio)) return false;
		var other:Radio = cast previous;
		return key == other.key && label == other.label && value == other.value && selected == other.selected
			&& enabled == other.enabled && hasSelectHandler == other.hasSelectHandler
			&& style == other.style;
	}

	public function body(context:BuildContext):ViewRoot return buildRadio(context, context.rootId("radio"));

	// Hover and press change only how the option looks: they rerun this scope, and the panel around it stays cached.

	function buildRadio(context:BuildContext, nodeId:haxeon.ui.core.WidgetId):RenderNode {
		var style = defaultStyle(context.theme.tokens).overriddenBy(this.style);
		// The indicator, its dot and its mark take the row's states.
		var authored = StyleState.empty();
		if (selected) authored |= StyleState.Selected;
		if (!enabled) authored |= StyleState.Disabled;
		var identity = new StyleIdentity(WidgetType, key.rawValue, key.rawValue);
		var computed = context.resolveStyled(nodeId, identity, style, authored, null);
		var node = context.createResolvedNode(nodeId, LayoutVisualKind.Box, computed.toNodeStyle());
		context.applyStyled(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		var semantics = new Semantics(AccessibilityRole.Radio, label, value);
		semantics.actions = AccessibilityAction.Activate;
		if (selected) semantics.states |= AccessibilityState.Selected;
		node.semantics = semantics;

		var indicatorStyle = new LayoutStyle {width = LayoutAxis.fixed(18.0), height = LayoutAxis.fixed(18.0)};
		indicatorStyle.radiusTopLeft = indicatorStyle.radiusTopRight = 9.0;
		indicatorStyle.radiusBottomLeft = indicatorStyle.radiusBottomRight = 9.0;
		indicatorStyle.childAlignX = LayoutAlignmentX.Center;
		indicatorStyle.childAlignY = LayoutAlignmentY.Center;
		indicatorStyle.childDistribution = LayoutDistribution.Center;
		var indicatorIdentity = new StyleIdentity(IndicatorType, key.rawValue + ":indicator");
		var indicatorComputed = context.resolveStyled(nodeId, indicatorIdentity, indicatorStyle, authored, null, false);
		var indicator = context.createResolvedNode(context.rootId("indicator"),
			LayoutVisualKind.Box, indicatorComputed.toNodeStyle());
		context.applyStyled(indicator, indicatorIdentity, indicatorComputed, authored, nodeId);
		var dotStyle = new LayoutStyle {width = LayoutAxis.fixed(12.0), height = LayoutAxis.fixed(12.0)};
		dotStyle.radiusTopLeft = dotStyle.radiusTopRight = 6.0;
		dotStyle.radiusBottomLeft = dotStyle.radiusBottomRight = 6.0;
		dotStyle.childAlignX = LayoutAlignmentX.Center;
		dotStyle.childAlignY = LayoutAlignmentY.Center;
		dotStyle.childDistribution = LayoutDistribution.Center;
		var dotIdentity = new StyleIdentity(DotType, key.rawValue + ":dot");
		var dotComputed = context.resolveStyled(nodeId, dotIdentity, dotStyle, authored, null, false);
		var dot = context.createResolvedNode(context.rootId("dot"), LayoutVisualKind.Box, dotComputed.toNodeStyle());
		context.applyStyled(dot, dotIdentity, dotComputed, authored, nodeId);
		var markStyle = new LayoutStyle {width = LayoutAxis.fixed(6.0), height = LayoutAxis.fixed(6.0)};
		markStyle.radiusTopLeft = markStyle.radiusTopRight = 3.0;
		markStyle.radiusBottomLeft = markStyle.radiusBottomRight = 3.0;
		var markIdentity = new StyleIdentity(MarkType, key.rawValue + ":mark");
		var markComputed = context.resolveStyled(nodeId, markIdentity, markStyle, authored, null, false);
		var mark = context.createResolvedNode(context.rootId("mark"), LayoutVisualKind.Box, markComputed.toNodeStyle());
		context.applyStyled(mark, markIdentity, markComputed, authored, nodeId);
		dot.add(mark);
		indicator.add(dot);
		node.add(indicator);

		var text = context.createNode(context.rootId("label"), LayoutVisualKind.Text);
		text.text = label;
		text.applyTextStyle(context.resolveTextRole(TextRole.Label)
			.withTextColor(context.theme.textRoleColor(TextRole.Label,
			enabled)));
		var fontSource = computed.source(StyleProperty.FontSize);
		var letterSource = computed.source(StyleProperty.LetterSpacing);
		if (fontSource != null && fontSource.layer != "framework") text.textStyle =
			text.textStyle.withFontSize(computed.getNumber(StyleProperty.FontSize));
		if (letterSource != null && letterSource.layer != "framework") text.textStyle =
			text.textStyle.withLetterSpacing(computed.getNumber(StyleProperty.LetterSpacing));
		node.add(text);
		if (enabled && hasSelectHandler) {
			var latest = context.latestOf(this);
			var select = (_:UiEvent) -> {
				latest().onSelect(value);
			};
			node.onActivate(select);
		}
		return node;
	}

	static function defaultStyle(tokens:haxeon.ui.theme.ThemeTokens):LayoutStyle {
		var result = new LayoutStyle {
			direction = LayoutDirection.LeftToRight,
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(tokens.choiceHeight),
			padding = tokens.choicePadding,
			childGap = tokens.choiceLabelGap,
			childAlignY = LayoutAlignmentY.Center
		};
		return result;
	}
}

package haxeon.ui.widgets.controls;
import haxeon.ui.CornerRadii;
import haxeon.ui.core.Component;
import haxeon.ui.core.Handler;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.text.Text;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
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
struct Radio implements Component implements Equatable {
	/** The style type of a radio button, "radio". */
	public static final Kind = StyleType("radio");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The style type of its ring, "radio-indicator". */
	public static final IndicatorType = StyleType("radio-indicator");

	/** The style type of its dot, "radio-dot". */
	public static final DotType = StyleType("radio-dot");

	/** The style type of its check mark, "radio-mark". */
	public static final MarkType = StyleType("radio-mark");

	/** The theme's rules for radio buttons, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Kind), ThemeRules.labelText()),
		ThemeRules.textColor(Kind, \ThemeTokens.textDisabled, null, StyleState.Disabled),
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
	public final onSelect:Null<Handler<(String) -> Void>>;

	/**
	 * A single radio button; `RadioGroup` lays out a set of them and keeps one chosen. Throws when `value` is empty.
	 */
	public function new(label:String,
			value:String,
			selected:Bool = false,
			?onSelect:(String) -> Void,
			?style:LayoutStyle,
			enabled:Bool = true, ?styleId:String) {
		this.styleId = styleId;
		if (value == null || value.isEmpty()) throw Exception("Radio value must be non-empty");
		this.label = label ?? "";
		this.value = value;
		this.selected = selected;
		this.enabled = enabled;
		this.style = style;
		this.onSelect = onSelect == null ? null : Handler(onSelect);
	}

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot return buildRadio(context, context.rootId("radio"));

	// Hover and press change only how the option looks: they rerun this scope, and the panel around it stays cached.

	function buildRadio(context:BuildContext, nodeId:haxeon.ui.core.NodeId):RenderNode {
		var style = defaultStyle(context);
		style.assignFrom(this.style);
		// The indicator, its dot and its mark take the row's states.
		var authored = StyleState.empty();
		if (selected) authored |= StyleState.Selected;
		if (!enabled) authored |= StyleState.Disabled;
		var identity = StyleIdentity(Kind, styleId);
		var computed = context.resolveStyled(nodeId, identity, style, authored, null);
		var node = context.createResolvedNodeFromBox(nodeId, LayoutVisualKind.Box, computed.toNodeStyleBox());
		context.applyStyled(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		node.semantics = Semantics(AccessibilityRole.Radio, label, value,
			states: selected ? AccessibilityState.Selected : AccessibilityState.empty(),
			actions: AccessibilityAction.Activate);

		var indicatorStyle = LayoutStyle {
			width = LayoutAxis.fixed(context.rem(1.125)),
			height = LayoutAxis.fixed(context.rem(1.125))
		};
		indicatorStyle.radius = CornerRadii.all(context.rem(0.5625));
		indicatorStyle.childAlignX = LayoutAlignmentX.Center;
		indicatorStyle.childAlignY = LayoutAlignmentY.Center;
		indicatorStyle.childDistribution = LayoutDistribution.Center;
		var indicatorIdentity = StyleIdentity(IndicatorType);
		var indicatorComputed = context.resolveStyled(nodeId, indicatorIdentity, indicatorStyle, authored, null, false);
		var indicator = context.createResolvedNodeFromBox(context.rootId("indicator"),
			LayoutVisualKind.Box, indicatorComputed.toNodeStyleBox());
		context.applyStyled(indicator, indicatorIdentity, indicatorComputed, authored, nodeId);
		var dotStyle = LayoutStyle {
			width = LayoutAxis.fixed(context.rem(0.75)),
			height = LayoutAxis.fixed(context.rem(0.75))
		};
		dotStyle.radius = CornerRadii.all(context.rem(0.375));
		dotStyle.childAlignX = LayoutAlignmentX.Center;
		dotStyle.childAlignY = LayoutAlignmentY.Center;
		dotStyle.childDistribution = LayoutDistribution.Center;
		var dotIdentity = StyleIdentity(DotType);
		var dotComputed = context.resolveStyled(nodeId, dotIdentity, dotStyle, authored, null, false);
		var dot = context.createResolvedNodeFromBox(context.rootId("dot"), LayoutVisualKind.Box,
			dotComputed.toNodeStyleBox());
		context.applyStyled(dot, dotIdentity, dotComputed, authored, nodeId);
		var markStyle = LayoutStyle {
			width = LayoutAxis.fixed(context.rem(0.375)),
			height = LayoutAxis.fixed(context.rem(0.375))
		};
		markStyle.radius = CornerRadii.all(context.rem(0.1875));
		var markIdentity = StyleIdentity(MarkType);
		var markComputed = context.resolveStyled(nodeId, markIdentity, markStyle, authored, null, false);
		var mark = context.createResolvedNodeFromBox(context.rootId("mark"), LayoutVisualKind.Box,
			markComputed.toNodeStyleBox());
		context.applyStyled(mark, markIdentity, markComputed, authored, nodeId);
		dot.add(mark);
		indicator.add(dot);
		node.add(indicator);

		var text = context.createNode(context.rootId("label"), LayoutVisualKind.Text);
		text.text = label;
		// The control's rules give its text style; the label inherits it, states and application rules included.
		Text.styleText(context, text, TextRole.Body, null, null, computed);
		node.add(text);
		if (enabled && onSelect != null) {
			var select = (_:UiEvent) -> {
				var handler = onSelect;
				handler?.call(value);
			};
			node.onActivate(select);
		}
		return node;
	}

	static function defaultStyle(context:BuildContext):LayoutStyle {
		var tokens = context.theme.tokens;
		var result = LayoutStyle {
			direction = LayoutDirection.LeftToRight,
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(context.pixels(tokens.choiceHeight)),
			padding = context.insets(tokens.choicePadding),
			childGap = context.pixels(tokens.choiceLabelGap),
			childAlignY = LayoutAlignmentY.Center
		};
		return result;
	}
}

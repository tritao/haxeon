package haxeon.ui.widgets.controls;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutNode;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.LayoutStyle.LayoutAlignmentX;

/**
 * Shared Haxe implementation for checkbox and switch-style boolean controls. The caller owns the value: activation flips
 * this instance's observable `checked`, which reruns the control's scope at once, and reports it through `onChange`; a
 * parent that builds again with another value replaces it.
 */
class BinaryControl implements View implements Observable {
	/** The style type of a checkbox, "checkbox". */
	public static final CheckboxType = new StyleType("checkbox");

	/** The style type of a checkbox's box, "checkbox-indicator". */
	public static final CheckboxIndicatorType = new StyleType("checkbox-indicator");

	/** The style type of a toggle, "toggle". */
	public static final ToggleType = new StyleType("toggle");

	/** The style type of a toggle's track, "toggle-indicator". */
	public static final ToggleIndicatorType = new StyleType("toggle-indicator");

	/** The style type of a toggle's thumb, "toggle-thumb". */
	public static final ToggleThumbType = new StyleType("toggle-thumb");

	/** The theme's rules for check boxes and toggles, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.textColor(CheckboxType, \ThemeTokens.textPrimary),
		ThemeRules.textColor(CheckboxType, \ThemeTokens.textDisabled, null, StyleState.Disabled),
		ThemeRules.textColor(ToggleType, \ThemeTokens.textPrimary),
		ThemeRules.textColor(ToggleType, \ThemeTokens.textDisabled, null, StyleState.Disabled),
		ThemeRules.background(CheckboxIndicatorType, \ThemeTokens.borderStrong),
		ThemeRules.background(CheckboxIndicatorType, \ThemeTokens.accent, null, StyleState.Checked),
		ThemeRules.background(CheckboxIndicatorType, \ThemeTokens.border, null, StyleState.Disabled),
		ThemeRules.rule(ThemeRules.select(ToggleIndicatorType), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.borderStrong),
			StyleValue.alignX(LayoutAlignmentX.Start)
		]),
		ThemeRules.rule(ThemeRules.select(ToggleIndicatorType, null, StyleState.Checked), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.accent),
			StyleValue.alignX(LayoutAlignmentX.End)
		]),
		ThemeRules.background(ToggleIndicatorType, \ThemeTokens.border, null, StyleState.Disabled),
		ThemeRules.rule(ThemeRules.select(ToggleThumbType), [
			StyleValue.background(Color.rgba(0.98, 0.98, 0.99, 1.0))
		])
	];

	/** Identifies the control among its siblings, so its state survives rebuilds: required, and never empty. */
	public final key:String;

	/** The text beside the box or switch, and its accessible name unless `accessibilityLabel` gives one. */
	public final label:String;

	/** Names the control for assistive technology when its visible label is elsewhere, as in a property row. */
	public final accessibilityLabel:Null<String>;

	// Activation writes these two on the mounted instance, which a later build reads (`readChecked`); descriptions as
	// values replace them with the view's own state.

	/** Whether the control is on. Activation flips it and then calls `onChange` with the new value. */
	public var checked(default, null):Bool;

	/** Checkbox aggregate state; activation clears it and toggles checked. */
	public var indeterminate(default, null):Bool;
	/** Whether the control reacts to input; true unless set otherwise. */
	public final enabled:Bool;

	/** Called with the new value after the user turns the control on or off. */
	public final onChange:Null<Bool->Void>;
	final toggle:Bool;

	/** The caller's style: the fields it assigns, over the theme's choice row (`ThemeTokens.choiceHeight`, `choicePadding`). */
	final style:Null<LayoutStyle>;

	/**
	 * A control labelled `label`, shown as a switch when `toggle` and as a checkbox otherwise; `Checkbox` and `Toggle` pick
	 * one. Its row is the theme's choice height unless `style` sets a height. Throws when `key` is empty.
	 */
	public function new(key:String, label:String, checked:Bool, toggle:Bool, ?onChange:Bool->Void, ?style:LayoutStyle,
			?accessibilityLabel:String, indeterminate:Bool = false, enabled:Bool = true) {
		if (key == null || key.isEmpty()) throw "Boolean controls require a stable key";
		this.key = key;
		this.label = label == null ? "" : label;
		this.checked = checked;
		this.toggle = toggle;
		this.onChange = onChange;
		this.style = style;
		this.accessibilityLabel = accessibilityLabel;
		this.indeterminate = indeterminate;
		this.enabled = enabled;
	}

	public function scopeKey():Null<String> return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is BinaryControl)) return false;
		var other:BinaryControl = cast previous;
		return key == other.key && label == other.label && accessibilityLabel == other.accessibilityLabel
			&& checked == other.checked && indeterminate == other.indeterminate && enabled == other.enabled
			&& (onChange == null) == (other.onChange == null) && toggle == other.toggle
			&& style == other.style;
	}

	/** Mounts the control as `View.build` does, then reads the live control's `checked` in the enclosing scope. */
	public function build(context:BuildContext):ViewRoot {
		var root = context.mountComponent(this);
		// The enclosing scope reads the live control's `checked` too, so activation reruns it: callers commonly keep the
		// flag in a plain field and branch on it, as in a "show advanced" switch, and that read is not tracked. An equal
		// description keeps the mounted instance, which is the one activation writes.
		if (onChange != null) {
			var live:Null<BinaryControl> = cast context.mountedComponent(root);
			(live == null ? this : live).readChecked();
		}
		return root;
	}

	function readChecked():Bool return checked;

	public function body(context:BuildContext):ViewRoot return buildControl(context,
		context.rootId(toggle ? "toggle" : "checkbox"));

	function buildControl(context:BuildContext,
			nodeId:haxeon.ui.core.WidgetId):RenderNode {
		var tokens = context.theme.tokens, style = defaultStyle(tokens).overriddenBy(this.style);
		// The indicator before its label, whatever the caller's style says.
		style.direction = LayoutDirection.LeftToRight;
		style.childAlignY = LayoutAlignmentY.Center;
		style.childGap = tokens.choiceLabelGap;
		// The indicator and its thumb take the control's states.
		var authored = StyleState.empty();
		if (checked) authored |= StyleState.Checked;
		if (!enabled) authored |= StyleState.Disabled;
		var identity = new StyleIdentity(toggle ? ToggleType : CheckboxType, key, key);
		var computed = context.resolveStyled(nodeId, identity, style, authored);
		var node = context.createResolvedNode(nodeId, LayoutVisualKind.Box, computed.toNodeStyle());
		context.applyStyled(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		var semantics = new Semantics(toggle ? AccessibilityRole.Switch : AccessibilityRole.Checkbox,
			accessibilityLabel == null ? label : accessibilityLabel,
			indeterminate ? "mixed" : checked ? "true" : "false");
		semantics.actions = toggle ? AccessibilityAction.Toggle : AccessibilityAction.Activate;
		if (checked) semantics.states |= AccessibilityState.Checked;
		if (!enabled) semantics.states |= AccessibilityState.Disabled;
		node.semantics = semantics;

		var indicatorStyle = new LayoutStyle {
			width = LayoutAxis.fixed(toggle ? 34.0 : 19.0),
			height = LayoutAxis.fixed(toggle ? 19.0 : 19.0)
		};
		if (!toggle) {
			indicatorStyle.radiusTopLeft = indicatorStyle.radiusTopRight = 4.0;
			indicatorStyle.radiusBottomLeft = indicatorStyle.radiusBottomRight = 4.0;
		} else {
			indicatorStyle.radiusTopLeft = indicatorStyle.radiusTopRight = 10.0;
			indicatorStyle.radiusBottomLeft = indicatorStyle.radiusBottomRight = 10.0;
			indicatorStyle.padding = new Insets(2.0, 2.0, 2.0, 2.0);
			indicatorStyle.childAlignY = LayoutAlignmentY.Center;
		}
		var indicatorIdentity = new StyleIdentity(toggle ? ToggleIndicatorType : CheckboxIndicatorType,
			key + ":indicator");
		var indicatorComputed = context.resolveStyled(nodeId, indicatorIdentity, indicatorStyle, authored, null, false);
		var indicator = context.createResolvedNode(context.rootId("indicator"),
			toggle ? LayoutVisualKind.Box : LayoutVisualKind.Custom, indicatorComputed.toNodeStyle());
		context.applyStyled(indicator, indicatorIdentity, indicatorComputed, authored, nodeId);
		if (toggle) {
			var thumbStyle = new LayoutStyle {width = LayoutAxis.fixed(15.0), height = LayoutAxis.fixed(15.0)};
			thumbStyle.radiusTopLeft = thumbStyle.radiusTopRight = 7.5;
			thumbStyle.radiusBottomLeft = thumbStyle.radiusBottomRight = 7.5;
			var thumbIdentity = new StyleIdentity(ToggleThumbType, key + ":thumb");
			var thumbComputed = context.resolveStyled(nodeId, thumbIdentity, thumbStyle, authored, null, false);
			var thumb = context.createResolvedNode(context.rootId("thumb"), LayoutVisualKind.Box,
				thumbComputed.toNodeStyle());
			context.applyStyled(thumb, thumbIdentity, thumbComputed, authored, nodeId);
			indicator.add(thumb);
		}
		if (!toggle) {
			indicator.onPaint((canvas, _) -> {
				if (!checked && !indeterminate) return;
				var mark = checked ? Color.rgba(1.0, 1.0, 1.0, 1.0) : context.theme.tokens.textPrimary;
				if (indeterminate) {
					canvas.fillRect(new Rect(4, 8, 11, 3), mark);
					return;
				}
				canvas.withState(target -> {
					target.translate(5.5, 10.5);
					target.rotate(0.7853981634);
					target.fillRect(new Rect(-2.5, -1.1, 5.0, 2.2), mark);
				});
				canvas.withState(target -> {
					target.translate(11.0, 8.5);
					target.rotate(-0.7853981634);
					target.fillRect(new Rect(-5.5, -1.1, 11.0, 2.2), mark);
				});
			}, "checked:" + checked + ":mixed:" + indeterminate);
		}
		node.add(indicator);
		var labelNode = context.createNode(context.rootId("label"), LayoutVisualKind.Text);
		labelNode.text = label;
		labelNode.applyTextStyle(context.resolveTextRole(TextRole.Label)
			.withTextColor(context.theme.textRoleColor(TextRole.Label,
			enabled)));
		var fontSource = computed.source(StyleProperty.FontSize);
		var letterSource = computed.source(StyleProperty.LetterSpacing);
		if (fontSource != null && fontSource.layer != "framework") labelNode.textStyle =
			labelNode.textStyle.withFontSize(computed.getNumber(StyleProperty.FontSize));
		if (letterSource != null && letterSource.layer != "framework") labelNode.textStyle =
			labelNode.textStyle.withLetterSpacing(computed.getNumber(StyleProperty.LetterSpacing));
		node.add(labelNode);

		var latest = context.latestOf(this);
		var activate = (event:UiEvent) -> {
			if (!enabled) return;
			indeterminate = false;
			checked = !checked;
			semantics.value = checked ? "true" : "false";
			if (checked) semantics.states |= AccessibilityState.Checked;
			else semantics.states = semantics.states.remove(AccessibilityState.Checked);
			var handler = latest().onChange;
			if (handler != null) handler(checked);
		};
		node.onActivate(activate);
		return node;
	}

	static function defaultStyle(tokens:haxeon.ui.theme.ThemeTokens):LayoutStyle {
		var result = new LayoutStyle {padding = tokens.choicePadding, height = LayoutAxis.fixed(tokens.choiceHeight)};
		return result;
	}
}

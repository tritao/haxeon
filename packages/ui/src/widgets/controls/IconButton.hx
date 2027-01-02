package haxeon.ui.widgets.controls;

import haxeon.ui.core.Component;
import haxeon.ui.core.Handler;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.controls.Button;

import haxeon.ui.Insets;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LengthUnit;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.Icon;

/** Accessible icon-only button with a required non-visual label. */
struct IconButton implements Component implements Equatable {
	/** The kind of component it is, "icon-button". */
	public static final Kind = StyleType("icon-button");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The class an icon button adds to `Button.Kind`. */
	public static final IconButtonClass = StyleClass("icon-button");

	/** The theme's rules for icon-only utility buttons, over its tokens. */
	@:processWide("the theme's rules, only ever read")
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Button.Kind, IconButtonClass), [
			StyleValue.background(ThemeRules.Clear),
			StyleValue.borderWidth(0.0),
			StyleValue.padding(Insets(0.25, 0.25, 0.25, 0.25), Rem)
		]),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceHover, IconButtonClass, StyleState.Hovered),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceSunken, IconButtonClass, StyleState.Pressed),
		ThemeRules.border(Button.Kind, \ThemeTokens.focusRing, 1.0, IconButtonClass, StyleState.FocusVisible),
		ThemeRules.clearBackground(Button.Kind, IconButtonClass, StyleState.Disabled)
	];

	static final IconClasses = [IconButtonClass];

	/** The icon shown. */
	public final icon:IconName;

	/** The button's accessible name, which assistive technology reads and a tooltip may show: required. */
	public final label:String;

	/** The button's box. */
	public final style:LayoutStyle;

	/** Whether the button reacts to input. */
	public final enabled:Bool;

	/** Called when the button is activated by a click, a tap, or the keyboard. */
	public final onClick:Null<Handler<() -> Void>>;

	/** A button showing `icon` and named `label`. Throws when `key` or `label` is empty. */
	public function new(icon:IconName,
			label:String,
			?onClick:() -> Void,
			?style:LayoutStyle,
			enabled:Bool = true, ?styleId:String) {
		this.styleId = styleId;
		if (label == null
			|| label.isEmpty()) {
			throw Exception("Icon buttons require accessible label");
		}
		this.icon = icon;
		this.label = label;
		this.onClick = onClick == null ? null : Handler(onClick);
		this.style = style ?? LayoutStyle();
		this.enabled = enabled;
	}

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot return buildButton(context,
		context.rootId("icon-button"));

	function buildButton(context:BuildContext, id:haxeon.ui.core.NodeId):RenderNode {
		var _ = Rules;
		var authored = enabled ? StyleState.empty() : StyleState.Disabled;
		var identity = StyleIdentity(Button.Kind, styleId, IconClasses);
		var computed = context.resolveStyledLocal(id, identity, style, authored);
		var node = context.createResolvedNodeFromBox(id, LayoutVisualKind.Box, computed.toNodeStyleBox());
		context.applyStyledFlags(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		node.semantics = Semantics(AccessibilityRole.Button, label,
			states: enabled ? AccessibilityState.empty() : AccessibilityState.Disabled,
			actions: AccessibilityAction.Activate);
		if (enabled) {
			var clickHandler = onClick;
			if (clickHandler != null) {
				final target:Handler<() -> Void> = clickHandler;
				node.onActivate(_ -> target.call());
			}
		}
		var preferred = node.states.contains(StyleState.Hovered) || node.states.contains(StyleState.Pressed)
			? context.theme.tokens.textPrimary : context.theme.tokens.textSecondary;
		var foreground = context.theme.buttonLabelColor(enabled, node.style.background, preferred);
		node.add(Icon(icon, null, foreground).build(context));
		return node;
	}
}

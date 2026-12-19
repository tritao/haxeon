package haxeon.ui.widgets.controls;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.core.RenderNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Key;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeTokens;

/** Compositional Haxe button; the native engine sees only box and text nodes. */
struct Button implements Component implements Equatable {
	/** The style type of buttons, "button". */
	public static final Kind = new StyleType("button");

	/** The class of a `ButtonVariant.Secondary` button. */
	public static final SecondaryClass = new StyleClass("secondary");

	/** The class of a `ButtonVariant.Navigation` button. */
	public static final NavigationClass = new StyleClass("navigation");

	/** The theme's rules for buttons and their classes, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Kind), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.accent),
			StyleValue.insetsToken(StyleProperty.Padding, \ThemeTokens.buttonPadding)
		].concat(StyleValue.radiusAllToken(\ThemeTokens.radiusMedium))),
		ThemeRules.background(Kind, \ThemeTokens.accentPressed, null, StyleState.Selected),
		ThemeRules.border(Kind, \ThemeTokens.textOnAccent, 1.0, null, StyleState.Focused),
		ThemeRules.background(Kind, \ThemeTokens.accentHover, null, StyleState.Hovered),
		ThemeRules.background(Kind, \ThemeTokens.accentPressed, null, StyleState.Pressed),
		ThemeRules.background(Kind, \ThemeTokens.surfaceSunken, null, StyleState.Disabled),
		ThemeRules.background(Kind, \ThemeTokens.surfaceRaised, NavigationClass),
		ThemeRules.background(Kind, \ThemeTokens.surfaceHover, NavigationClass, StyleState.Hovered),
		ThemeRules.background(Kind, \ThemeTokens.surfaceSunken, NavigationClass, StyleState.Pressed),
		ThemeRules.border(Kind, \ThemeTokens.focusRing, 1.0, NavigationClass, StyleState.Focused),
		ThemeRules.background(Kind, \ThemeTokens.selection, NavigationClass, StyleState.Selected),
		// A state rule outranks a class's resting rule, so each class says what it looks like disabled: its resting
		// background, with the label dimmed, not the base button's sunken one.
		ThemeRules.background(Kind, \ThemeTokens.surfaceRaised, NavigationClass, StyleState.Disabled),
		ThemeRules.rule(ThemeRules.select(Kind, SecondaryClass), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceRaised),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.border),
			StyleValue.borderWidth(1.0)
		]),
		ThemeRules.rule(ThemeRules.select(Kind, SecondaryClass, StyleState.Hovered), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceHover),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.borderStrong)
		]),
		ThemeRules.background(Kind, \ThemeTokens.surfaceSunken, SecondaryClass, StyleState.Pressed),
		ThemeRules.rule(ThemeRules.select(Kind, SecondaryClass, StyleState.Focused), [
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.focusRing)
		]),
		ThemeRules.background(Kind, \ThemeTokens.selection, SecondaryClass, StyleState.Selected),
		// Disabled, it loses its outline as well as its raised fill, so it does not read as a control that can be pressed.
		ThemeRules.rule(ThemeRules.select(Kind, SecondaryClass, StyleState.Disabled), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.borderWidth(0.0)
		])
	];

	static final NoClasses:Array<StyleClass> = [];
	static final SecondaryClasses:Array<StyleClass> = [SecondaryClass];
	static final NavigationClasses:Array<StyleClass> = [NavigationClass];
	// The leading and trailing slots each hold the custom view or the icon, so a button with both icons keeps them apart.
	static final LeadingKey = new Key("leading");
	static final LabelKey = new Key("label");
	static final TrailingKey = new Key("trailing");


	/** The visible text, and the accessible name unless `accessibilityLabel` gives one. */
	public final label:String;

	/** Optional full name when compact visible text abbreviates an action. */
	public final accessibilityLabel:Null<String>;
	/** Optional label presentation; the button retains its full semantic label. */
	public final labelView:Null<View>;
	/** Fit a single-line label within the button content area. */
	public final ellipsizeLabel:Bool;
	/** The button's box: always laid out left to right with its content centred vertically, 8 pixels apart by default. */
	public final style:LayoutStyle;

	/** Typed selector classes used by composite controls and application styles. */
	public final classes:Array<StyleClass>;
	/** Theme-backed visual treatment; defaults to Secondary. Request Primary for the main action. */
	public final variant:ButtonVariant;
	/** Whether the button reacts to input; a disabled button is shown dimmed and never activates. */
	public final enabled:Bool;

	/** Shown as the current choice, as in a toggle group or a tab bar, and reported as selected to accessibility. */
	public final selected:Bool;

	/** Optional decorative icons rendered inside the button's single hit target. */
	public final leadingIcon:Null<IconName>;
	/** Custom decorative view inside the same button hit target. */
	public final leadingView:Null<View>;
	/** Custom decorative view after the label, inside the same hit target. */
	public final trailingView:Null<View>;

	/** Optional decorative icon after the label, such as a chevron for a menu. */
	public final trailingIcon:Null<IconName>;

	/** The size of the leading and trailing icons, in logical pixels; 16 by default. */
	public final iconSize:Float;
	final semanticDescription:Semantics;
	/** Called when the button is activated by a click, a tap, or the keyboard. */
	public final onClick:Null<Handler<Void->Void>>;
	/** Event-aware activation, useful for positioning a menu by its trigger; when set, it runs instead of `onClick`. */
	public final onClickEvent:Null<Handler<UiEvent->Void>>;

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/**
	 * A button showing `label` that calls `onClick` when activated. Every other input is optional and given by name, so a
	 * call names only what it changes: `new Button("Save", onClick: save, enabled: dirty, variant: ButtonVariant.Primary)`. `variant` picks
	 * the theme's treatment (Secondary by default), and `semantics` replaces the accessible description the button
	 * derives from its label and state.
	 */
	public function new(label:String,
			?style:LayoutStyle,
			?onClick:Void->Void,
			?enabled:Bool,
			?variant:ButtonVariant,
			?selected:Bool,
			?classes:Array<StyleClass>,
			?leadingIcon:IconName,
			?trailingIcon:IconName,
			?leadingView:View,
			?trailingView:View,
			?labelView:View,
			?ellipsizeLabel:Bool,
			?iconSize:Float,
			?accessibilityLabel:String,
			?onClickEvent:UiEvent->Void,
			?semantics:Semantics,
			?styleId:String) {
		this.label = label == null ? "" : label;
		this.accessibilityLabel = accessibilityLabel;
		this.styleId = styleId;
		this.style = style == null ? new LayoutStyle() : style;
		this.style.direction = LayoutDirection.LeftToRight;
		this.style.childAlignY = LayoutAlignmentY.Center;
		if (this.style.childGap == 0.0) this.style.childGap = 8.0;
		this.classes = classes == null || classes.length == 0 ? NoClasses : classes.copy();
		this.variant = variant == null ? ButtonVariant.Secondary : variant;
		this.onClick = onClick == null ? null : new Handler(onClick);
		this.onClickEvent = onClickEvent == null ? null : new Handler(onClickEvent);
		this.enabled = enabled == null ? true : enabled;
		this.selected = selected == true;
		this.labelView = labelView;
		this.ellipsizeLabel = ellipsizeLabel == true;
		this.leadingIcon = leadingIcon;
		this.leadingView = leadingView;
		this.trailingView = trailingView;
		this.trailingIcon = trailingIcon;
		this.iconSize = iconSize == null ? 16.0 : iconSize;
		semanticDescription = semantics == null ? new Semantics(AccessibilityRole.Button,
			accessibilityLabel == null ? this.label : accessibilityLabel) : semantics;
		if (semantics == null) semanticDescription.actions = AccessibilityAction.Activate;
		if (this.selected) semanticDescription.states |= AccessibilityState.Selected;
		// Disabled, it says so to assistive technology, as IconButton, Slider and TextField do; it already refuses focus.
		if (!this.enabled) semanticDescription.states |= AccessibilityState.Disabled;
	}

	public function kind():StyleType
		return Kind;

	/**
	 * Whether `other` describes the same button: its views alike (`Child.same`), its semantics alike (`Semantics.same`) and
	 * every other input equal. Callbacks always compare equal (`Handler`).
	 */
	public function equals(other:Button):Bool {
		if (styleId != other.styleId || classes.length != other.classes.length) return false;
		for (index in 0...classes.length) if (classes[index] != other.classes[index]) return false;
		return label == other.label && accessibilityLabel == other.accessibilityLabel
			&& Child.same(labelView, other.labelView) && ellipsizeLabel == other.ellipsizeLabel
			&& haxeon.Diff.mask(style, other.style) == 0 && variant == other.variant && enabled == other.enabled
			&& selected == other.selected && haxeon.Equality.equals(leadingIcon, other.leadingIcon)
			&& Child.same(leadingView, other.leadingView) && Child.same(trailingView, other.trailingView)
			&& haxeon.Equality.equals(trailingIcon, other.trailingIcon) && iconSize == other.iconSize
			&& Semantics.same(semanticDescription, other.semanticDescription) && onClick == other.onClick
			&& onClickEvent == other.onClickEvent;
	}

	public function body(context:BuildContext):ViewRoot return buildButton(context, context.rootId("button"));


	inline function hasActivation():Bool
		return enabled && (onClickEvent != null || onClick != null);

	function activate(event:UiEvent):Void {
		if (!enabled) return;
		var eventHandler = onClickEvent;
		if (eventHandler != null) eventHandler.call(event);
		else {
			var clickHandler = onClick;
			if (clickHandler != null) clickHandler.call();
		}
	}

	function buildButton(context:BuildContext, id:haxeon.ui.core.NodeId):RenderNode {
		var identity = styleIdentity();
		var authored = StyleState.empty();
		if (selected) authored |= StyleState.Selected;
		if (!enabled) authored |= StyleState.Disabled;
		var computed = context.resolveStyledLocal(id, identity, style, authored);
		var resolvedStyle = computed.toNodeStyle();
		var node = context.createResolvedNode(id, LayoutVisualKind.Box, resolvedStyle);
		context.applyStyledFlags(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		node.semantics = semanticDescription;
		if (hasActivation()) {
			// An equal description from a later parent run keeps this body: call its callback, not the one built here.
			node.onActivate(context.latestHandler((button:Button, event:UiEvent) -> button.activate(event)));
		}
		var customLabel = labelView;
		var leading = leadingView;
		var needsForeground = (leading == null && leadingIcon != null)
			|| (trailingView == null && trailingIcon != null)
			|| (customLabel == null && !label.isEmpty());
		var foreground = needsForeground ? context.theme.buttonLabelColor(enabled,
			resolvedStyle.background,
			variant == ButtonVariant.Primary ? context.theme.tokens.textOnAccent : context.theme.tokens.textPrimary)
			: context.theme.tokens.textPrimary;
		if (leading != null) node.add(context.buildStyledChild(LeadingKey, computed, leading));
		else if (leadingIcon != null) node.add(context.buildKeyed(LeadingKey, new Icon(leadingIcon, iconSize, foreground)));
		if (customLabel != null) {
			node.add(context.buildStyledChild(LabelKey, computed, customLabel));
		} else if (!label.isEmpty()) {
			node.add(buildLabel(context, computed, foreground));
		}
		var trailing = trailingView;
		if (trailing != null) node.add(context.buildStyledChild(TrailingKey, computed, trailing));
		else if (trailingIcon != null) node.add(context.buildKeyed(TrailingKey, new Icon(trailingIcon, iconSize, foreground)));
		return node;
	}

	// The label inherits the button's text style, size and spacing from its rules included, in the state's color.
	function buildLabel(context:BuildContext, computed:ComputedStyle, foreground:Color):ViewRoot {
		var previousSlot = context.slot;
		context.slot = previousSlot.child(LabelKey);
		defer context.slot = previousSlot;
		if (ellipsizeLabel)
			return context.withStyleParent(computed, () -> new MiddleEllipsisText(label, false,
				TextStyleOverride.foreground(foreground)).build(context));
		var text = context.createNode(context.rootId("label"), LayoutVisualKind.Text);
		text.text = label;
		Text.styleText(context, text, TextRole.Button, null, foreground, computed);
		return text;
	}

	/** The button's identity, the same for every build of this description: its classes with its variant's. */
	function styleIdentity():StyleIdentity {
		var resolvedClasses:Array<StyleClass>;
		if (classes.length == 0) {
			resolvedClasses = switch variant {
				case ButtonVariant.Navigation: NavigationClasses;
				case ButtonVariant.Secondary: SecondaryClasses;
				case ButtonVariant.Primary: NoClasses;
			};
		} else if (variant == ButtonVariant.Navigation) {
			resolvedClasses = classes.copy();
			resolvedClasses.push(NavigationClass);
		} else if (variant == ButtonVariant.Secondary) {
			resolvedClasses = classes.copy();
			resolvedClasses.push(SecondaryClass);
		} else {
			resolvedClasses = classes;
		}
		return new StyleIdentity(Kind, styleId, resolvedClasses);
	}
}

/** Semantic visual variants backed by theme-generated button state rules. */
enum ButtonVariant implements Hashable {
	/** The main action of a view, in the accent color: one per group of buttons. */
	Primary;

	/** A quiet item in a list of places, such as a sidebar entry or a title bar control; `selected` marks the current one. */
	Navigation;

	/** Any other action: the default. */
	Secondary;
}

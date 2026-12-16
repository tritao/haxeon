package haxeon.ui.theme;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
import haxeon.ui.properties.PropertyEditor;
import haxeon.ui.properties.PropertyInspector;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.controls.BinaryControl;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.ComboBox;
import haxeon.ui.widgets.controls.ProgressBar;
import haxeon.ui.widgets.controls.Radio;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.controls.SelectionPopup;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.overlays.Dialog;
import haxeon.ui.widgets.overlays.Menu;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.overlays.Tooltip;
import haxeon.ui.widgets.text.TextField;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.TextRole;

/** The look of a UI: its tokens, text roles and the built-in rules generated from them. */
class Theme {
	/** The colors and metrics the theme is built from. */
	public final tokens:ThemeTokens;

	/** The built-in rules for the standard widgets, generated from `tokens` by `refreshStyles`. */
	public final styles:StyleSheet;

	/** The fill behind selected text in a focused field. */
	public var textSelection:Color;

	/** The fill behind selected text in a field without focus. */
	public var textSelectionInactive:Color;

	/** The text caret's color. */
	public var textCaret:Color;

	/** The `Body` text role. */
	public var body:TextRoleStyle;

	/** The `Heading` text role. */
	public var heading:TextRoleStyle;

	/** The `Label` text role. */
	public var label:TextRoleStyle;

	/** The `Caption` text role. */
	public var caption:TextRoleStyle;

	/** The `Button` text role. */
	public var button:TextRoleStyle;

	/** A theme over `tokens`, or the default dark tokens when null. */
	public function new(?tokens:ThemeTokens) {
		this.tokens = tokens == null ? new ThemeTokens() : tokens;
		styles = new StyleSheet("Theme");
		textSelection = Color.rgba(0.2, 0.43, 0.82, 0.55);
		textSelectionInactive = Color.rgba(0.2, 0.43, 0.82, 0.30);
		textCaret = Color.rgba(0.96, 0.97, 0.99, 1.0);
		body = new TextRoleStyle(new TextStyle(), new ParagraphStyle(), this.tokens.textPrimary);
		heading = new TextRoleStyle(new TextStyle(24.0), new ParagraphStyle(), this.tokens.textPrimary);
		label = new TextRoleStyle(new TextStyle(14.0),
			new ParagraphStyle(TextWrap.None), this.tokens.textPrimary);
		caption = new TextRoleStyle(new TextStyle(12.0), new ParagraphStyle(), this.tokens.textSecondary);
		button = new TextRoleStyle(new TextStyle(),
			new ParagraphStyle(TextWrap.None), this.tokens.textOnAccent);
		refreshStyles();
	}

	/** The built-in light theme. */
	public static function light():Theme return palette(true);

	/** The built-in dark theme. */
	public static function dark():Theme return palette(false);

	static function palette(light:Bool):Theme {
		var tokens = new ThemeTokens {
			accent = light ? rgba(0.12, 0.37, 0.72) : rgba(0.25, 0.61, 0.89),
			accentHover = light ? rgba(0.16, 0.38, 0.69) : rgba(0.22, 0.48, 0.82),
			accentPressed = light ? rgba(0.11, 0.29, 0.54) : rgba(0.13, 0.34, 0.67),
			textPrimary = light ? rgba(0.10, 0.14, 0.21) : rgba(0.91, 0.94, 0.98),
			textSecondary = light ? rgba(0.32, 0.38, 0.47) : rgba(0.62, 0.68, 0.77),
			textDisabled = light ? rgba(0.38, 0.42, 0.49) : rgba(0.53, 0.55, 0.59),
			textOnAccent = rgba(1.0, 1.0, 1.0),
			surface = light ? rgba(0.98, 0.98, 1.0) : rgba(0.14, 0.16, 0.20),
			surfaceRaised = light ? rgba(0.87, 0.90, 0.95) : rgba(0.075, 0.10, 0.16),
			surfaceSunken = light ? rgba(0.93, 0.95, 0.98) : rgba(0.12, 0.15, 0.20),
			surfaceHover = light ? rgba(0.79, 0.85, 0.94) : rgba(0.12, 0.18, 0.28),
			border = light ? rgba(0.67, 0.72, 0.80) : rgba(0.32, 0.38, 0.48),
			borderStrong = light ? rgba(0.78, 0.81, 0.86) : rgba(0.45, 0.50, 0.58),
			focusRing = light ? rgba(0.22, 0.43, 0.73) : rgba(0.27, 0.52, 0.91),
			selection = light ? rgba(0.82, 0.89, 0.98) : rgba(0.16, 0.29, 0.50)
		};
		tokens.info = tokens.accent;
		tokens.success = light ? rgba(0.09, 0.47, 0.29) : rgba(0.35, 0.85, 0.69);
		tokens.warning = light ? rgba(0.68, 0.34, 0.03) : rgba(0.96, 0.58, 0.31);
		tokens.overlayBackdrop = rgba(0.0, 0.0, 0.0, 0.54);
		tokens.tooltipBackground = light ? rgba(0.13, 0.17, 0.23) : rgba(0.08, 0.09, 0.11);
		tokens.selectionPopupShadow = rgba(0.0, 0.0, 0.0, light ? 0.20 : 0.42);
		var theme = new Theme(tokens);
		theme.textCaret = tokens.textPrimary;
		return theme;
	}

	static inline function rgba(red:Float, green:Float, blue:Float,
			alpha:Float = 1.0):Color return Color.rgba(red, green, blue, alpha);

	static final Clear:Color = Color.rgba(0.0, 0.0, 0.0, 0.0);

	static function selector(widget:StyleType, ?cls:StyleClass, ?state:StyleState):StyleSelector {
		var sel = StyleSelector.widget(widget);
		if (cls != null) sel = sel.className(cls);
		if (state != null) sel = sel.state(state);
		return sel;
	}

	function bgRule(widget:StyleType, color:Color, ?cls:StyleClass, ?state:StyleState):Void
		styles.rule(selector(widget, cls, state), [StyleValue.background(color)]);

	function textRule(widget:StyleType, color:Color, ?cls:StyleClass, ?state:StyleState):Void
		styles.rule(selector(widget, cls, state), [StyleValue.textColor(color)]);

	function borderRule(widget:StyleType, color:Color, width:Float = 1.0, ?cls:StyleClass, ?state:StyleState):Void
		styles.rule(selector(widget, cls, state), [StyleValue.borderColor(color), StyleValue.borderWidth(width)]);

	static function withRadius(decls:Array<StyleValue>, r:Float):Array<StyleValue> {
		decls.push(StyleValue.radius(StyleProperty.RadiusTopLeft, r));
		decls.push(StyleValue.radius(StyleProperty.RadiusTopRight, r));
		decls.push(StyleValue.radius(StyleProperty.RadiusBottomRight, r));
		decls.push(StyleValue.radius(StyleProperty.RadiusBottomLeft, r));
		return decls;
	}

	/** Rebuilds `styles` after a change to `tokens`. */
	public function refreshStyles():Void {
		styles.clear();
		styles.rule(selector(Button.WidgetType), withRadius([
			StyleValue.background(tokens.accent),
			StyleValue.paddingSymmetric(tokens.spacingLarge, tokens.spacingMedium)
		], tokens.radiusMedium));
		bgRule(Button.WidgetType, tokens.accentPressed, null, StyleState.Selected);
		borderRule(Button.WidgetType, tokens.textOnAccent, 1.0, null, StyleState.Focused);
		bgRule(Button.WidgetType, tokens.accentHover, null, StyleState.Hovered);
		bgRule(Button.WidgetType, tokens.accentPressed, null, StyleState.Pressed);
		bgRule(Button.WidgetType, tokens.surfaceSunken, null, StyleState.Disabled);

		bgRule(Button.WidgetType, tokens.surfaceRaised, Button.NavigationClass);
		bgRule(Button.WidgetType, tokens.surfaceHover, Button.NavigationClass, StyleState.Hovered);
		bgRule(Button.WidgetType, tokens.surfaceSunken, Button.NavigationClass, StyleState.Pressed);
		borderRule(Button.WidgetType, tokens.focusRing, 1.0, Button.NavigationClass, StyleState.Focused);
		bgRule(Button.WidgetType, tokens.selection, Button.NavigationClass, StyleState.Selected);
		// A state rule outranks a class's resting rule, so each class says what it looks like disabled: its resting
		// background, with the label dimmed, not the base button's sunken one.
		bgRule(Button.WidgetType, tokens.surfaceRaised, Button.NavigationClass, StyleState.Disabled);

		styles.rule(selector(Button.WidgetType, Button.SecondaryClass), [
			StyleValue.background(tokens.surfaceRaised),
			StyleValue.borderColor(tokens.border), StyleValue.borderWidth(1.0)
		]);
		styles.rule(selector(Button.WidgetType, Button.SecondaryClass, StyleState.Hovered), [
			StyleValue.background(tokens.surfaceHover), StyleValue.borderColor(tokens.borderStrong)
		]);
		bgRule(Button.WidgetType, tokens.surfaceSunken, Button.SecondaryClass, StyleState.Pressed);
		styles.rule(selector(Button.WidgetType, Button.SecondaryClass, StyleState.Focused),
			[StyleValue.borderColor(tokens.focusRing)]);
		bgRule(Button.WidgetType, tokens.selection, Button.SecondaryClass, StyleState.Selected);
		bgRule(Button.WidgetType, tokens.surfaceSunken, Button.SecondaryClass, StyleState.Disabled);

		styles.rule(selector(Button.WidgetType, Tabs.HeaderClass), withRadius([
			StyleValue.fontSize(tokens.tabHeaderFontSize),
			StyleValue.background(Clear),
			StyleValue.padding(new Insets(10.0, 6.0, 10.0, 6.0))
		], 0.0));
		bgRule(Button.WidgetType, tokens.surfaceHover, Tabs.HeaderClass, StyleState.Hovered);
		bgRule(Button.WidgetType, tokens.surfaceRaised, Tabs.HeaderClass, StyleState.Selected);
		bgRule(Button.WidgetType, Clear, Tabs.HeaderClass, StyleState.Disabled);
		borderRule(Button.WidgetType, tokens.focusRing, 1.0, Tabs.HeaderClass, StyleState.Focused);

		bgRule(Button.WidgetType, Clear, Tabs.CloseClass);
		bgRule(Button.WidgetType, Clear, Tabs.CloseClass, StyleState.Focused);
		bgRule(Button.WidgetType, Clear, Tabs.CloseClass, StyleState.Pressed);
		bgRule(Button.WidgetType, tokens.surfaceHover, Tabs.CloseClass, StyleState.Hovered);
		bgRule(Button.WidgetType, Clear, Tabs.CloseClass, StyleState.Disabled);

		styles.rule(selector(Button.WidgetType, PropertyInspector.SectionHeaderClass), [
			StyleValue.background(Clear),
			StyleValue.borderWidth(0.0)
		]);
		bgRule(Button.WidgetType, tokens.surfaceHover, PropertyInspector.SectionHeaderClass, StyleState.Hovered);
		borderRule(Button.WidgetType, tokens.focusRing, 1.0, PropertyInspector.SectionHeaderClass, StyleState.Focused);

		styles.rule(selector(Button.WidgetType, Menu.ItemClass), withRadius([
			StyleValue.width(LayoutAxis.grow()),
			StyleValue.height(LayoutAxis.fit(30.0)),
			StyleValue.padding(new Insets(12.0, 5.0, 12.0, 5.0)),
			StyleValue.background(Clear)
		], 4.0));
		bgRule(Button.WidgetType, Clear, Menu.ItemClass, StyleState.Disabled);
		bgRule(Button.WidgetType, tokens.surfaceHover, Menu.ItemClass, StyleState.Hovered);
		bgRule(Button.WidgetType, tokens.surfaceHover, Menu.ItemClass, StyleState.Focused);
		bgRule(Button.WidgetType, tokens.surfaceRaised, Menu.ItemClass, StyleState.Pressed);

		styles.rule(selector(Button.WidgetType, Select.TriggerClass), [
			StyleValue.background(tokens.surfaceSunken),
			StyleValue.padding(new Insets(12.0, 8.0, 8.0, 8.0)),
			StyleValue.borderColor(tokens.border), StyleValue.borderWidth(1.0)
		]);
		bgRule(Button.WidgetType, tokens.surfaceHover, Select.TriggerClass, StyleState.Hovered);
		bgRule(Button.WidgetType, tokens.surfaceRaised, Select.TriggerClass, StyleState.Pressed);
		styles.rule(selector(Button.WidgetType, Select.TriggerClass, StyleState.Focused), [
			StyleValue.background(tokens.surfaceSunken), StyleValue.borderColor(tokens.accent),
			StyleValue.borderWidth(2.0)
		]);

		styles.rule(selector(Button.WidgetType, SelectionPopup.OptionClass), [
			StyleValue.background(Clear),
			StyleValue.padding(new Insets(28.0, 5.0, 10.0, 5.0))
		]);
		bgRule(Button.WidgetType, tokens.surfaceHover, SelectionPopup.OptionClass, StyleState.Hovered);
		bgRule(Button.WidgetType, tokens.surfaceHover, SelectionPopup.OptionClass, StyleState.Focused);
		bgRule(Button.WidgetType, tokens.selection, SelectionPopup.OptionClass, StyleState.Selected);

		styles.rule(selector(TextField.WidgetType), [
			StyleValue.textColor(tokens.textPrimary), StyleValue.background(tokens.surfaceSunken),
			StyleValue.borderColor(tokens.border), StyleValue.borderWidth(1.0)
		]);
		textRule(TextField.WidgetType, tokens.textDisabled, null, StyleState.Disabled);
		styles.rule(selector(TextField.WidgetType, null, StyleState.Focused),
			[StyleValue.borderColor(tokens.focusRing)]);

		styles.rule(selector(TextField.WidgetType, SearchField.InputClass), [
			StyleValue.background(Clear),
			StyleValue.padding(new Insets(0.0, 0.0, 0.0, 0.0)),
			StyleValue.borderWidth(0.0)
		]);
		styles.rule(selector(TextField.WidgetType, PropertyEditor.InputClass), [
			StyleValue.height(LayoutAxis.fixed(32.0)),
			StyleValue.padding(new Insets(8.0, 5.0, 8.0, 5.0)),
			StyleValue.textColor(tokens.textPrimary),
			StyleValue.background(tokens.surfaceSunken),
			StyleValue.borderColor(tokens.border),
			StyleValue.borderWidth(1.0)
		]);
		textRule(TextField.WidgetType, tokens.textDisabled, PropertyEditor.InputClass, StyleState.Disabled);
		styles.rule(selector(TextField.WidgetType, PropertyEditor.InputClass, StyleState.Hovered),
			[StyleValue.borderColor(tokens.borderStrong)]);
		styles.rule(selector(TextField.WidgetType, PropertyEditor.InputClass, StyleState.Focused),
			[StyleValue.borderColor(tokens.focusRing)]);

		styles.rule(selector(TextField.WidgetType, ComboBox.TriggerClass), withRadius([
			StyleValue.background(tokens.surfaceSunken),
			StyleValue.padding(new Insets(10.0, 8.0, 4.0, 8.0)),
			// Corners as a select trigger's: the two sit side by side.
			StyleValue.borderColor(tokens.border), StyleValue.borderWidth(1.0)
		], tokens.radiusMedium));
		bgRule(TextField.WidgetType, tokens.surfaceHover, ComboBox.TriggerClass, StyleState.Hovered);
		styles.rule(selector(TextField.WidgetType, ComboBox.TriggerClass, StyleState.Focused), [
			StyleValue.background(tokens.surfaceSunken), StyleValue.borderColor(tokens.accent),
			StyleValue.borderWidth(2.0)
		]);

		// A control inside a field (a combo box's toggle): it shows the field's background and border through it, and marks
		// hover, press and focus inside them. It overrides every state the default `secondary` class sets.
		styles.rule(selector(Button.WidgetType, ComboBox.AccessoryClass), withRadius([
			StyleValue.background(Clear),
			StyleValue.padding(new Insets(0.0, 0.0, 0.0, 0.0)),
			StyleValue.borderWidth(0.0)
		], tokens.radiusSmall));
		bgRule(Button.WidgetType, tokens.surfaceRaised, ComboBox.AccessoryClass, StyleState.Hovered);
		bgRule(Button.WidgetType, tokens.surfaceSunken, ComboBox.AccessoryClass, StyleState.Pressed);
		borderRule(Button.WidgetType, tokens.focusRing, 1.0, ComboBox.AccessoryClass, StyleState.Focused);
		bgRule(Button.WidgetType, Clear, ComboBox.AccessoryClass, StyleState.Selected);
		bgRule(Button.WidgetType, Clear, ComboBox.AccessoryClass, StyleState.Disabled);

		for (widget in [BinaryControl.CheckboxType, BinaryControl.ToggleType, Radio.WidgetType]) {
			textRule(widget, tokens.textPrimary);
			textRule(widget, tokens.textDisabled, null, StyleState.Disabled);
		}

		bgRule(BinaryControl.CheckboxIndicatorType, tokens.borderStrong);
		bgRule(BinaryControl.CheckboxIndicatorType, tokens.accent, null, StyleState.Checked);
		bgRule(BinaryControl.CheckboxIndicatorType, tokens.border, null, StyleState.Disabled);

		styles.rule(selector(BinaryControl.ToggleIndicatorType), [
			StyleValue.background(tokens.borderStrong), StyleValue.alignX(LayoutAlignmentX.Start)
		]);
		styles.rule(selector(BinaryControl.ToggleIndicatorType, null, StyleState.Checked), [
			StyleValue.background(tokens.accent), StyleValue.alignX(LayoutAlignmentX.End)
		]);
		bgRule(BinaryControl.ToggleIndicatorType, tokens.border, null, StyleState.Disabled);
		bgRule(BinaryControl.ToggleThumbType, Color.rgba(0.98, 0.98, 0.99, 1.0));

		bgRule(Radio.IndicatorType, tokens.borderStrong);
		bgRule(Radio.IndicatorType, tokens.accent, null, StyleState.Selected);
		bgRule(Radio.IndicatorType, tokens.border, null, StyleState.Disabled);
		bgRule(Radio.DotType, tokens.surface);
		bgRule(Radio.MarkType, Clear);
		bgRule(Radio.MarkType, tokens.accent, null, StyleState.Selected);
		styles.rule(selector(Radio.MarkType, null, StyleState.Selected).state(StyleState.Disabled),
			[StyleValue.background(tokens.border)]);

		styles.rule(selector(Slider.WidgetType), [
			StyleValue.sliderTrackColor(tokens.borderStrong),
			StyleValue.sliderFillColor(tokens.accent),
			StyleValue.sliderThumbColor(tokens.textPrimary)
		]);
		styles.rule(selector(Slider.WidgetType, null, StyleState.Disabled), [
			StyleValue.sliderTrackColor(tokens.border),
			StyleValue.sliderFillColor(tokens.border),
			StyleValue.sliderThumbColor(tokens.textDisabled)
		]);
		bgRule(SplitView.DividerType,
			Color.rgba(tokens.textPrimary.red, tokens.textPrimary.green, tokens.textPrimary.blue,
			0.14));
		bgRule(SplitView.DividerType, tokens.accent, null, StyleState.Focused);
		bgRule(SplitView.DividerType, tokens.accentHover, null, StyleState.Hovered);
		bgRule(SplitView.DividerType, tokens.accentPressed, null, StyleState.Pressed);
		styles.rule(selector(ProgressBar.WidgetType), [
			StyleValue.progressTrackColor(tokens.surfaceSunken),
			StyleValue.progressFillColor(tokens.accent)
		]);
		styles.rule(selector(Popup.ContentType), withRadius([
			StyleValue.padding(new Insets(8.0, 8.0, 8.0, 8.0)),
			StyleValue.background(tokens.surface)
		], 5.0));
		styles.rule(selector(SelectionPopup.WidgetType), withRadius([
			StyleValue.background(tokens.surface), StyleValue.borderColor(tokens.border),
			StyleValue.borderWidth(1.0), StyleValue.shadowColor(tokens.selectionPopupShadow),
			StyleValue.number(StyleProperty.ShadowOffsetY, 3.0), StyleValue.shadowBlur(8.0)
		], tokens.radiusMedium));
		bgRule(Popup.BackdropType, tokens.overlayBackdrop);
		bgRule(Dialog.BackdropType, tokens.overlayBackdrop);
		styles.rule(selector(Dialog.PanelType), withRadius([
			StyleValue.padding(new Insets(24.0, 24.0, 24.0, 24.0)),
			StyleValue.background(tokens.surface),
			StyleValue.number(StyleProperty.ChildGap, 16.0)
		], 8.0));
		textRule(Dialog.HeadingType, tokens.textPrimary);
		styles.rule(selector(Tooltip.WidgetType), withRadius([
			StyleValue.fontSize(tokens.tooltipFontSize),
			StyleValue.padding(new Insets(10.0, 7.0, 10.0, 7.0)),
			StyleValue.background(tokens.surfaceRaised),
			StyleValue.textColor(tokens.textPrimary),
			StyleValue.shadowColor(tokens.selectionPopupShadow),
			StyleValue.number(StyleProperty.ShadowOffsetY, 2.0),
			StyleValue.shadowBlur(3.0)
		], tokens.radiusSmall));
	}

	/** The body text color, or the disabled one. */
	public function textColor(enabled:Bool):Color
		return textRoleColor(TextRole.Body, enabled);

	/** Resolves a role's normal color while applying the shared disabled state. */
	public function textRoleColor(role:TextRole, enabled:Bool):Color
		return enabled ? textRole(role).color : tokens.textDisabled;

	static final White:Color = Color.rgba(1, 1, 1, 1);
	static final Black:Color = Color.rgba(0, 0, 0, 1);

	/** Resolve the foreground against the actual state background, including custom fills. */
	public function buttonLabelColor(enabled:Bool, background:Null<Color>, ?preferred:Color):Color {
		if (!enabled) return tokens.textDisabled;
		var fill = background == null ? tokens.surface
			: Color.rgba(background.red * background.alpha + tokens.surface.red * (1 - background.alpha),
			background.green * background.alpha + tokens.surface.green * (1 - background.alpha),
			background.blue * background.alpha + tokens.surface.blue * (1 - background.alpha), 1);
		var foreground = preferred == null ? button.color : preferred;
		if (contrastRatio(foreground, fill) >= 4.5) return foreground;
		return contrastRatio(White, fill) >= contrastRatio(Black, fill) ? White : Black;
	}

	/** Keeps decorative ink muted where possible, with contrast measured after blending. */
	public static function contrastingDecoration(preferred:Color, background:Color):Color {
		// Neutral gray keeps whitespace subordinate to text. Aim for a modest
		// decorative contrast rather than the stronger contrast of readable text.
		var gray = (preferred.red + preferred.green + preferred.blue) / 3;
		var ink = Color.rgba(gray, gray, gray, preferred.alpha).compositeOver(background);
		var ratio = contrastRatio(ink, background);
		if (ratio >= 2 && ratio <= 2.5) return ink;
		var white = Color.rgba(1, 1, 1), black = Color.rgba(0, 0, 0);
		var backgroundGray = (background.red + background.green + background.blue) / 3;
		var target = ratio > 2.5 ? Color.rgba(backgroundGray, backgroundGray, backgroundGray) : contrastRatio(white,
			background) >= contrastRatio(black, background) ? white : black;
		var low = 0.0, high = 1.0;
		for (_ in 0...12) {
			var amount = (low + high) / 2;
			var candidate = Color.rgba(gray + (target.red - gray) * amount,
				gray + (target.green - gray) * amount, gray + (target.blue - gray) * amount);
			if ((contrastRatio(candidate, background) > 2.25) == (ratio > 2.5)) low = amount;
			else high = amount;
		}
		var amount = (low + high) / 2;
		return Color.rgba(gray + (target.red - gray) * amount,
			gray + (target.green - gray) * amount, gray + (target.blue - gray) * amount);
	}

	/** WCAG relative luminance ratio for opaque UI colors. */
	public static function contrastRatio(left:Color, right:Color):Float {
		var a = luminance(left), b = luminance(right);
		return (a.max(b) + 0.05) / (a.min(b) + 0.05);
	}

	static function luminance(color:Color):Float
		return channelLuminance(color.red) * 0.2126 + channelLuminance(color.green) * 0.7152
			+ channelLuminance(color.blue) * 0.0722;

	/** Returns the complete concrete style associated with a semantic role. */
	public function textRole(role:TextRole):TextRoleStyle {
		return switch role {
			case Body: body;
			case Heading: heading;
			case Label: label;
			case Caption: caption;
			case Button: button;
		};
	}

	static inline function channelLuminance(channel:Float):Float
		return channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055).pow(2.4);

	/** The fill of a check box, toggle or radio indicator in the given state. */
	public function controlColor(selected:Bool, enabled:Bool):Color {
		if (!enabled)
			return tokens.border;
		return selected ? tokens.accent : tokens.borderStrong;
	}

}

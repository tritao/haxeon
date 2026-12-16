package haxeon.ui.theme;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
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

	static function selector(widget:String, ?cls:String, ?state:StyleState):StyleSelector {
		var sel = StyleSelector.widget(widget);
		if (cls != null) sel = sel.className(cls);
		if (state != null) sel = sel.state(state);
		return sel;
	}

	function bgRule(widget:String, color:Color, ?cls:String, ?state:StyleState):Void
		styles.rule(selector(widget, cls, state), [StyleValue.background(color)]);

	function textRule(widget:String, color:Color, ?cls:String, ?state:StyleState):Void
		styles.rule(selector(widget, cls, state), [StyleValue.textColor(color)]);

	function borderRule(widget:String, color:Color, width:Float = 1.0, ?cls:String, ?state:StyleState):Void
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
		styles.rule(selector("button"), withRadius([
			StyleValue.background(tokens.accent),
			StyleValue.paddingSymmetric(tokens.spacingLarge, tokens.spacingMedium)
		], tokens.radiusMedium));
		bgRule("button", tokens.accentPressed, null, StyleState.Selected);
		borderRule("button", tokens.textOnAccent, 1.0, null, StyleState.Focused);
		bgRule("button", tokens.accentHover, null, StyleState.Hovered);
		bgRule("button", tokens.accentPressed, null, StyleState.Pressed);
		bgRule("button", tokens.surfaceSunken, null, StyleState.Disabled);

		bgRule("button", tokens.surfaceRaised, "navigation");
		bgRule("button", tokens.surfaceHover, "navigation", StyleState.Hovered);
		bgRule("button", tokens.surfaceSunken, "navigation", StyleState.Pressed);
		borderRule("button", tokens.focusRing, 1.0, "navigation", StyleState.Focused);
		bgRule("button", tokens.selection, "navigation", StyleState.Selected);
		// A state rule outranks a class's resting rule, so each class says what it looks like disabled: its resting
		// background, with the label dimmed, not the base button's sunken one.
		bgRule("button", tokens.surfaceRaised, "navigation", StyleState.Disabled);

		styles.rule(selector("button", "secondary"), [
			StyleValue.background(tokens.surfaceRaised),
			StyleValue.borderColor(tokens.border), StyleValue.borderWidth(1.0)
		]);
		styles.rule(selector("button", "secondary", StyleState.Hovered), [
			StyleValue.background(tokens.surfaceHover), StyleValue.borderColor(tokens.borderStrong)
		]);
		bgRule("button", tokens.surfaceSunken, "secondary", StyleState.Pressed);
		styles.rule(selector("button", "secondary", StyleState.Focused),
			[StyleValue.borderColor(tokens.focusRing)]);
		bgRule("button", tokens.selection, "secondary", StyleState.Selected);
		bgRule("button", tokens.surfaceSunken, "secondary", StyleState.Disabled);

		styles.rule(selector("button", "tab-header"), withRadius([
			StyleValue.fontSize(tokens.tabHeaderFontSize),
			StyleValue.background(Clear),
			StyleValue.padding(new Insets(10.0, 6.0, 10.0, 6.0))
		], 0.0));
		bgRule("button", tokens.surfaceHover, "tab-header", StyleState.Hovered);
		bgRule("button", tokens.surfaceRaised, "tab-header", StyleState.Selected);
		bgRule("button", Clear, "tab-header", StyleState.Disabled);
		borderRule("button", tokens.focusRing, 1.0, "tab-header", StyleState.Focused);

		bgRule("button", Clear, "tab-close");
		bgRule("button", Clear, "tab-close", StyleState.Focused);
		bgRule("button", Clear, "tab-close", StyleState.Pressed);
		bgRule("button", tokens.surfaceHover, "tab-close", StyleState.Hovered);
		bgRule("button", Clear, "tab-close", StyleState.Disabled);

		styles.rule(selector("button", "viewport-tool"), withRadius([
			StyleValue.height(LayoutAxis.fixed(30.0)),
			StyleValue.padding(new Insets(7.0, 5.0, 7.0, 5.0)),
			StyleValue.background(Clear),
			StyleValue.borderWidth(0.0)
		], 0.0));
		bgRule("button", tokens.surfaceHover, "viewport-tool", StyleState.Hovered);
		bgRule("button", tokens.surfaceRaised, "viewport-tool", StyleState.Pressed);
		bgRule("button", tokens.selection, "viewport-tool", StyleState.Selected);
		styles.rule(selector("button", "viewport-tool", StyleState.Focused), [
			StyleValue.background(Clear),
			StyleValue.borderColor(tokens.focusRing),
			StyleValue.borderWidth(1.0)
		]);
		styles.rule(selector("button", "viewport-tool", StyleState.Selected).state(StyleState.Focused),
			[StyleValue.background(tokens.selection)]);
		bgRule("button", Clear, "viewport-tool", StyleState.Disabled);

		styles.rule(selector("button", "inspector-section-header"), [
			StyleValue.background(Clear),
			StyleValue.borderWidth(0.0)
		]);
		bgRule("button", tokens.surfaceHover, "inspector-section-header", StyleState.Hovered);
		borderRule("button", tokens.focusRing, 1.0, "inspector-section-header", StyleState.Focused);

		styles.rule(selector("button", "menu-item"), withRadius([
			StyleValue.width(LayoutAxis.grow()),
			StyleValue.height(LayoutAxis.fit(30.0)),
			StyleValue.padding(new Insets(12.0, 5.0, 12.0, 5.0)),
			StyleValue.background(Clear)
		], 4.0));
		bgRule("button", Clear, "menu-item", StyleState.Disabled);
		bgRule("button", tokens.surfaceHover, "menu-item", StyleState.Hovered);
		bgRule("button", tokens.surfaceHover, "menu-item", StyleState.Focused);
		bgRule("button", tokens.surfaceRaised, "menu-item", StyleState.Pressed);

		styles.rule(selector("button", "select-trigger"), [
			StyleValue.background(tokens.surfaceSunken),
			StyleValue.padding(new Insets(12.0, 8.0, 8.0, 8.0)),
			StyleValue.borderColor(tokens.border), StyleValue.borderWidth(1.0)
		]);
		bgRule("button", tokens.surfaceHover, "select-trigger", StyleState.Hovered);
		bgRule("button", tokens.surfaceRaised, "select-trigger", StyleState.Pressed);
		styles.rule(selector("button", "select-trigger", StyleState.Focused), [
			StyleValue.background(tokens.surfaceSunken), StyleValue.borderColor(tokens.accent),
			StyleValue.borderWidth(2.0)
		]);

		styles.rule(selector("button", "selection-option"), [
			StyleValue.background(Clear),
			StyleValue.padding(new Insets(28.0, 5.0, 10.0, 5.0))
		]);
		bgRule("button", tokens.surfaceHover, "selection-option", StyleState.Hovered);
		bgRule("button", tokens.surfaceHover, "selection-option", StyleState.Focused);
		bgRule("button", tokens.selection, "selection-option", StyleState.Selected);

		styles.rule(selector("text-field"), [
			StyleValue.textColor(tokens.textPrimary), StyleValue.background(tokens.surfaceSunken),
			StyleValue.borderColor(tokens.border), StyleValue.borderWidth(1.0)
		]);
		textRule("text-field", tokens.textDisabled, null, StyleState.Disabled);
		styles.rule(selector("text-field", null, StyleState.Focused),
			[StyleValue.borderColor(tokens.focusRing)]);

		styles.rule(selector("text-field", "search-input"), [
			StyleValue.background(Clear),
			StyleValue.padding(new Insets(0.0, 0.0, 0.0, 0.0)),
			StyleValue.borderWidth(0.0)
		]);
		styles.rule(selector("text-field", "property-input"), [
			StyleValue.height(LayoutAxis.fixed(32.0)),
			StyleValue.padding(new Insets(8.0, 5.0, 8.0, 5.0)),
			StyleValue.textColor(tokens.textPrimary),
			StyleValue.background(tokens.surfaceSunken),
			StyleValue.borderColor(tokens.border),
			StyleValue.borderWidth(1.0)
		]);
		textRule("text-field", tokens.textDisabled, "property-input", StyleState.Disabled);
		styles.rule(selector("text-field", "property-input", StyleState.Hovered),
			[StyleValue.borderColor(tokens.borderStrong)]);
		styles.rule(selector("text-field", "property-input", StyleState.Focused),
			[StyleValue.borderColor(tokens.focusRing)]);

		styles.rule(selector("text-field", "combo-trigger"), withRadius([
			StyleValue.background(tokens.surfaceSunken),
			StyleValue.padding(new Insets(10.0, 8.0, 4.0, 8.0)),
			// Corners as a select trigger's: the two sit side by side.
			StyleValue.borderColor(tokens.border), StyleValue.borderWidth(1.0)
		], tokens.radiusMedium));
		bgRule("text-field", tokens.surfaceHover, "combo-trigger", StyleState.Hovered);
		styles.rule(selector("text-field", "combo-trigger", StyleState.Focused), [
			StyleValue.background(tokens.surfaceSunken), StyleValue.borderColor(tokens.accent),
			StyleValue.borderWidth(2.0)
		]);

		// A control inside a field (a combo box's toggle): it shows the field's background and border through it, and marks
		// hover, press and focus inside them. It overrides every state the default `secondary` class sets.
		styles.rule(selector("button", "field-accessory"), withRadius([
			StyleValue.background(Clear),
			StyleValue.padding(new Insets(0.0, 0.0, 0.0, 0.0)),
			StyleValue.borderWidth(0.0)
		], tokens.radiusSmall));
		bgRule("button", tokens.surfaceRaised, "field-accessory", StyleState.Hovered);
		bgRule("button", tokens.surfaceSunken, "field-accessory", StyleState.Pressed);
		borderRule("button", tokens.focusRing, 1.0, "field-accessory", StyleState.Focused);
		bgRule("button", Clear, "field-accessory", StyleState.Selected);
		bgRule("button", Clear, "field-accessory", StyleState.Disabled);

		for (widget in ["checkbox", "toggle", "radio"]) {
			textRule(widget, tokens.textPrimary);
			textRule(widget, tokens.textDisabled, null, StyleState.Disabled);
		}

		bgRule("checkbox-indicator", tokens.borderStrong);
		bgRule("checkbox-indicator", tokens.accent, null, StyleState.Checked);
		bgRule("checkbox-indicator", tokens.border, null, StyleState.Disabled);

		styles.rule(selector("toggle-indicator"), [
			StyleValue.background(tokens.borderStrong), StyleValue.alignX(LayoutAlignmentX.Start)
		]);
		styles.rule(selector("toggle-indicator", null, StyleState.Checked), [
			StyleValue.background(tokens.accent), StyleValue.alignX(LayoutAlignmentX.End)
		]);
		bgRule("toggle-indicator", tokens.border, null, StyleState.Disabled);
		bgRule("toggle-thumb", Color.rgba(0.98, 0.98, 0.99, 1.0));

		bgRule("radio-indicator", tokens.borderStrong);
		bgRule("radio-indicator", tokens.accent, null, StyleState.Selected);
		bgRule("radio-indicator", tokens.border, null, StyleState.Disabled);
		bgRule("radio-dot", tokens.surface);
		bgRule("radio-mark", Clear);
		bgRule("radio-mark", tokens.accent, null, StyleState.Selected);
		styles.rule(selector("radio-mark", null, StyleState.Selected).state(StyleState.Disabled),
			[StyleValue.background(tokens.border)]);

		styles.rule(selector("slider"), [
			StyleValue.sliderTrackColor(tokens.borderStrong),
			StyleValue.sliderFillColor(tokens.accent),
			StyleValue.sliderThumbColor(tokens.textPrimary)
		]);
		styles.rule(selector("slider", null, StyleState.Disabled), [
			StyleValue.sliderTrackColor(tokens.border),
			StyleValue.sliderFillColor(tokens.border),
			StyleValue.sliderThumbColor(tokens.textDisabled)
		]);
		bgRule("split-divider", Color.rgba(tokens.textPrimary.red, tokens.textPrimary.green, tokens.textPrimary.blue,
			0.14));
		bgRule("split-divider", tokens.accent, null, StyleState.Focused);
		bgRule("split-divider", tokens.accentHover, null, StyleState.Hovered);
		bgRule("split-divider", tokens.accentPressed, null, StyleState.Pressed);
		styles.rule(selector("progress-bar"), [
			StyleValue.progressTrackColor(tokens.surfaceSunken),
			StyleValue.progressFillColor(tokens.accent)
		]);
		styles.rule(selector("popup-content"), withRadius([
			StyleValue.padding(new Insets(8.0, 8.0, 8.0, 8.0)),
			StyleValue.background(tokens.surface)
		], 5.0));
		styles.rule(selector("selection-popup"), withRadius([
			StyleValue.background(tokens.surface), StyleValue.borderColor(tokens.border),
			StyleValue.borderWidth(1.0), StyleValue.shadowColor(tokens.selectionPopupShadow),
			StyleValue.number(StyleProperty.ShadowOffsetY, 3.0), StyleValue.shadowBlur(8.0)
		], tokens.radiusMedium));
		bgRule("popup-backdrop", tokens.overlayBackdrop);
		bgRule("dialog-backdrop", tokens.overlayBackdrop);
		styles.rule(selector("dialog-panel"), withRadius([
			StyleValue.padding(new Insets(24.0, 24.0, 24.0, 24.0)),
			StyleValue.background(tokens.surface),
			StyleValue.number(StyleProperty.ChildGap, 16.0)
		], 8.0));
		textRule("dialog-heading", tokens.textPrimary);
		styles.rule(selector("tooltip"), withRadius([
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

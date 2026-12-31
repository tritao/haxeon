package haxeon.ui.theme;

import haxeon.ui.Color;
import haxeon.ui.TextStyle;
import haxeon.ui.style.StyleSheet;

/** The look of a UI: its tokens and the standard widgets' rules over them. */
class Theme {
	/** The colors and metrics the theme is built from. */
	public final tokens:ThemeTokens;

	/**
	 * The rules of the standard widgets, which each widget declares over the tokens (`ThemeRules`). Every theme shares
	 * them; `tokens` gives their values.
	 */
	public final styles:StyleSheet;

	/** The fill behind selected text in a focused field. */
	public var textSelection:Color;

	/** The fill behind selected text in a field without focus. */
	public var textSelectionInactive:Color;

	/** The text caret's color. */
	public var textCaret:Color;

	/** A theme over `tokens`, or the default dark tokens when null. */
	public function new(?tokens:ThemeTokens) {
		this.tokens = tokens ?? ThemeTokens();
		styles = ThemeRules.sheet;
		textSelection = Color.rgba(0.2, 0.43, 0.82, 0.55);
		textSelectionInactive = Color.rgba(0.2, 0.43, 0.82, 0.30);
		textCaret = Color.rgba(0.96, 0.97, 0.99, 1.0);
	}

	/** The built-in light theme. */
	public static function light():Theme return palette(true);

	/** The built-in dark theme. */
	public static function dark():Theme return palette(false);

	static function palette(light:Bool):Theme {
		var tokens = ThemeTokens {
			isDark = !light,
			accent = light ? rgba(0.11, 0.35, 0.69) : rgba(0.25, 0.61, 0.89),
			accentHover = light ? rgba(0.14, 0.37, 0.68) : rgba(0.32, 0.67, 0.94),
			accentPressed = light ? rgba(0.10, 0.28, 0.54) : rgba(0.20, 0.54, 0.84),
			textPrimary = light ? rgba(0.10, 0.14, 0.21) : rgba(0.91, 0.94, 0.98),
			textSecondary = light ? rgba(0.28, 0.34, 0.43) : rgba(0.67, 0.73, 0.82),
			textDisabled = light ? rgba(0.38, 0.42, 0.49) : rgba(0.53, 0.55, 0.59),
			textOnAccent = light ? rgba(1.0, 1.0, 1.0) : rgba(0.04, 0.08, 0.14),
			surface = light ? rgba(0.98, 0.98, 1.0) : rgba(0.14, 0.16, 0.20),
			surfaceRaised = light ? rgba(0.87, 0.90, 0.95) : rgba(0.075, 0.10, 0.16),
			surfaceSunken = light ? rgba(0.93, 0.95, 0.98) : rgba(0.12, 0.15, 0.20),
			surfaceHover = light ? rgba(0.86, 0.90, 0.96) : rgba(0.12, 0.18, 0.28),
			border = light ? rgba(0.67, 0.72, 0.80) : rgba(0.32, 0.38, 0.48),
			borderStrong = light ? rgba(0.78, 0.81, 0.86) : rgba(0.45, 0.50, 0.58),
			focusRing = light ? rgba(0.22, 0.43, 0.73) : rgba(0.27, 0.52, 0.91),
			selection = light ? rgba(0.81, 0.89, 0.98) : rgba(0.13, 0.24, 0.42)
		};
		tokens.info = light ? tokens.accent : rgba(0.45, 0.74, 0.97);
		tokens.infoSurface = rgba(0.26, 0.58, 0.96, light ? 0.14 : 0.18);
		tokens.success = light ? rgba(0.04, 0.38, 0.18) : rgba(0.36, 0.88, 0.56);
		tokens.successSurface = rgba(0.18, 0.74, 0.42, light ? 0.16 : 0.20);
		tokens.warning = light ? rgba(0.52, 0.27, 0.01) : rgba(0.98, 0.76, 0.24);
		tokens.warningSurface = rgba(0.96, 0.68, 0.14, light ? 0.18 : 0.20);
		tokens.danger = light ? rgba(0.66, 0.10, 0.13) : rgba(0.98, 0.52, 0.53);
		tokens.dangerSurface = rgba(0.84, 0.22, 0.22, light ? 0.14 : 0.20);
		tokens.axisX = light ? rgba(0.80, 0.22, 0.22) : rgba(0.94, 0.40, 0.40);
		tokens.axisY = light ? rgba(0.09, 0.49, 0.25) : rgba(0.26, 0.76, 0.46);
		tokens.axisZ = light ? rgba(0.16, 0.42, 0.82) : rgba(0.35, 0.64, 0.96);
		tokens.overlayBackdrop = rgba(0.0, 0.0, 0.0, 0.54);
		tokens.tooltipBackground = light ? rgba(0.13, 0.17, 0.23) : rgba(0.08, 0.09, 0.11);
		tokens.selectionPopupShadow = rgba(0.0, 0.0, 0.0, light ? 0.20 : 0.42);
		tokens.separator = rgba(tokens.textPrimary.red, tokens.textPrimary.green, tokens.textPrimary.blue, 0.14);
		tokens.textHighlight = rgba(tokens.accent.red, tokens.accent.green, tokens.accent.blue, 0.20);
		tokens.codeBackground = rgba(tokens.textPrimary.red, tokens.textPrimary.green, tokens.textPrimary.blue, 0.08);
		var theme = Theme(tokens);
		theme.textCaret = tokens.textPrimary;
		return theme;
	}

	static inline function rgba(red:Float, green:Float, blue:Float,
			alpha:Float = 1.0):Color return Color.rgba(red, green, blue, alpha);

	/** The body text color, or the disabled one. */
	public function textColor(enabled:Bool):Color
		return enabled ? tokens.textPrimary : tokens.textDisabled;

	static final White:Color = Color.rgba(1, 1, 1, 1);
	static final Black:Color = Color.rgba(0, 0, 0, 1);

	/** Resolve the foreground against the actual state background, including custom fills. */
	public function buttonLabelColor(enabled:Bool, background:Null<Color>, ?preferred:Color):Color {
		if (!enabled) return tokens.textDisabled;
		var fill = background == null ? tokens.surface
			: Color.rgba(background.red * background.alpha + tokens.surface.red * (1 - background.alpha),
			background.green * background.alpha + tokens.surface.green * (1 - background.alpha),
			background.blue * background.alpha + tokens.surface.blue * (1 - background.alpha), 1);
		var foreground = preferred ?? tokens.textOnAccent;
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

	static inline function channelLuminance(channel:Float):Float
		return channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055).pow(2.4);

	/** The fill of a check box, toggle or radio indicator in the given state. */
	public function controlColor(selected:Bool, enabled:Bool):Color {
		if (!enabled)
			return tokens.border;
		return selected ? tokens.accent : tokens.borderStrong;
	}

}

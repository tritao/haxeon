package haxeon.ui.theme;

import haxeon.ui.Color;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleType;
import haxeon.ui.style.StyleValue;

/**
 * The rules widgets declare over the theme's tokens. Each widget adds its own beside its code, in a static the program
 * initialises when it uses the widget, so a program holds the rules of the widgets it has. The rules refer to tokens
 * (`\ThemeTokens.accent`) rather than copy their values, so one sheet serves every theme: the active theme's tokens
 * give the values when a style is resolved.
 */
class ThemeRules {
	/** The sheet every theme layers under the application's rules. */
	public static final sheet:StyleSheet = new StyleSheet("Theme");

	/** Adds a rule setting `declarations` on the boxes `selector` matches. */
	public static function rule(selector:StyleSelector, declarations:Array<StyleValue>):StyleRule
		return sheet.rule(selector, declarations);

	/** Selects the boxes of `type`, narrowed to `className` and `state` when given. */
	public static function select(type:StyleType, ?className:StyleClass, ?state:StyleState):StyleSelector {
		var result = StyleSelector.widget(type);
		if (className != null) result = result.className(className);
		if (state != null) result = result.state(state);
		return result;
	}

	/** Adds a rule setting the background of `type`'s boxes to the token `color`. */
	public static function background(type:StyleType, color:KeyPath<ThemeTokens, Color>, ?className:StyleClass,
			?state:StyleState):StyleRule
		return rule(select(type, className, state), [StyleValue.colorToken(StyleProperty.Background, color)]);

	/** Adds a rule clearing the background of `type`'s boxes. */
	public static function clearBackground(type:StyleType, ?className:StyleClass, ?state:StyleState):StyleRule
		return rule(select(type, className, state), [StyleValue.background(Clear)]);

	/** Adds a rule setting the text color of `type`'s boxes to the token `color`. */
	public static function textColor(type:StyleType, color:KeyPath<ThemeTokens, Color>, ?className:StyleClass,
			?state:StyleState):StyleRule
		return rule(select(type, className, state), [StyleValue.colorToken(StyleProperty.TextColor, color)]);

	/** Adds a rule drawing a border of `width` in the token `color` around `type`'s boxes. */
	public static function border(type:StyleType, color:KeyPath<ThemeTokens, Color>, width:Float = 1.0,
			?className:StyleClass, ?state:StyleState):StyleRule
		return rule(select(type, className, state), [
			StyleValue.colorToken(StyleProperty.BorderColor, color),
			StyleValue.borderWidth(width)
		]);

	/** No color: a background that shows what is behind. */
	public static final Clear:Color = Color.rgba(0.0, 0.0, 0.0, 0.0);
}

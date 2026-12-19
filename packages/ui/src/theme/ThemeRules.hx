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

	/**
	 * The style type of the root every widget inherits from when no container passes it a style: what running text
	 * looks like before any role or rule changes it.
	 */
	public static final RootType = new StyleType("root");

	/** The theme's rules for the root, over its tokens. */
	public static final RootRules:Array<StyleRule> = [
		sheet.rule(StyleSelector.widget(RootType), [
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textPrimary),
			StyleValue.numberToken(StyleProperty.FontSize, \ThemeTokens.bodyFontSize)
		])
	];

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

	/**
	 * The text style of a control whose label sits beside it, as a check box's does: the label inherits it, so a rule
	 * on the control restyles its label.
	 */
	public static function labelText():Array<StyleValue>
		return [
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textPrimary),
			StyleValue.numberToken(StyleProperty.FontSize, \ThemeTokens.labelFontSize),
			StyleValue.textWrap(haxeon.ui.TextStyle.TextWrap.None),
			StyleValue.lineHeight(0.0)
		];

	/** No color: a background that shows what is behind. */
	public static final Clear:Color = Color.rgba(0.0, 0.0, 0.0, 0.0);
}

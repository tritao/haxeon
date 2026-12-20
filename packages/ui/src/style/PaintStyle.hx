package haxeon.ui.style;

import haxeon.ui.Color;

/**
 * The values of a computed style besides its node's (`NodeStyle`) and its chains and mask: border, shadow, opacity,
 * the colors of progress bars and sliders, text, and what a span of text draws with its glyphs. Each starts at its
 * property's default.
 */
internal struct PaintStyle implements Diffable implements Equatable {
	public var borderColor:Color;
	public var borderWidth:Float;
	public var shadowColor:Color;
	public var shadowOffsetX:Float;
	public var shadowOffsetY:Float;
	public var shadowBlur:Float;
	public var shadowSpread:Float;
	public var opacity:Float;
	public var progressTrackColor:Color;
	public var progressFillColor:Color;
	public var sliderTrackColor:Color;
	public var sliderFillColor:Color;
	public var sliderThumbColor:Color;
	public var textColor:Color;
	public var fontSize:Float;
	public var letterSpacing:Float;
	public var font:Int;
	public var fontWeight:Int;
	public var fontStyle:Int;
	public var textWrap:Int;
	public var textAlignment:Int;
	public var lineHeight:Float;
	public var textDirection:Int;
	public var tabWidth:Int;
	public var textDecorationLine:Int;
	public var textDecorationColor:Color;
	public var textMark:Color;

	public function new() {
		borderColor = StyleProperty.BorderColor.defaultValue;
		borderWidth = StyleProperty.BorderWidth.defaultValue;
		shadowColor = StyleProperty.ShadowColor.defaultValue;
		shadowOffsetX = StyleProperty.ShadowOffsetX.defaultValue;
		shadowOffsetY = StyleProperty.ShadowOffsetY.defaultValue;
		shadowBlur = StyleProperty.ShadowBlur.defaultValue;
		shadowSpread = StyleProperty.ShadowSpread.defaultValue;
		opacity = StyleProperty.Opacity.defaultValue;
		progressTrackColor = StyleProperty.ProgressTrackColor.defaultValue;
		progressFillColor = StyleProperty.ProgressFillColor.defaultValue;
		sliderTrackColor = StyleProperty.SliderTrackColor.defaultValue;
		sliderFillColor = StyleProperty.SliderFillColor.defaultValue;
		sliderThumbColor = StyleProperty.SliderThumbColor.defaultValue;
		textColor = StyleProperty.TextColor.defaultValue;
		fontSize = StyleProperty.FontSize.defaultValue;
		letterSpacing = StyleProperty.LetterSpacing.defaultValue;
		font = StyleProperty.Font.defaultValue;
		fontWeight = StyleProperty.FontWeight.defaultValue;
		fontStyle = StyleProperty.FontStyle.defaultValue;
		textWrap = StyleProperty.TextWrap.defaultValue;
		textAlignment = StyleProperty.TextAlignment.defaultValue;
		lineHeight = StyleProperty.LineHeight.defaultValue;
		textDirection = StyleProperty.TextDirection.defaultValue;
		tabWidth = StyleProperty.TabWidth.defaultValue;
		textDecorationLine = StyleProperty.TextDecorationLine.defaultValue;
		textDecorationColor = StyleProperty.TextDecorationColor.defaultValue;
		textMark = StyleProperty.TextMark.defaultValue;
	}
}

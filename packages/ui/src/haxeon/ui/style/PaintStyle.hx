package haxeon.ui.style;

import haxeon.ui.Color;

/**
 * The values of a computed style besides its node's (`NodeStyle`) and its chains and mask: border, shadow, opacity,
 * the colors of progress bars and sliders, and text. Each starts at its property's default.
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
	}
}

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

/** Shared immutable holder for a resolved `PaintStyle`, interned across equal computed styles. */
internal class PaintStyleBox {
	static var defaultBox:Null<PaintStyleBox> = null;

	public function new(public final fingerprint:Int, public final value:PaintStyle) {}

	public static function defaultInstance():PaintStyleBox {
		var existing = defaultBox;
		if (existing != null) return existing;
		var style = PaintStyle();
		var created = PaintStyleBox(std.Diff.fingerprint(style), style);
		defaultBox = created;
		return created;
	}

	public static function of(style:PaintStyle):PaintStyleBox {
		var def = defaultInstance();
		if (sameExact(style, def.value)) return def;
		return PaintStyleBox(std.Diff.fingerprint(style), style);
	}

	static inline function sameZero(left:Float, right:Float):Bool
		return left == right ? (left != 0.0 || 1.0 / left == 1.0 / right) : (left != left && right != right);

	static inline function sameColor(a:Color, b:Color):Bool
		return sameZero(a.red, b.red) && sameZero(a.green, b.green)
			&& sameZero(a.blue, b.blue) && sameZero(a.alpha, b.alpha);

	/** Bit-exact equality including signed zero (`-0.0` vs `0.0`) so interned boxes preserve inherited zero signs. */
	public static function sameExact(a:PaintStyle, b:PaintStyle):Bool {
		if (std.Diff.mask(a, b) != 0) return false;
		return sameColor(a.borderColor, b.borderColor) && sameZero(a.borderWidth, b.borderWidth)
			&& sameColor(a.shadowColor, b.shadowColor) && sameZero(a.shadowOffsetX, b.shadowOffsetX)
			&& sameZero(a.shadowOffsetY, b.shadowOffsetY) && sameZero(a.shadowBlur, b.shadowBlur)
			&& sameZero(a.shadowSpread, b.shadowSpread) && sameZero(a.opacity, b.opacity)
			&& sameColor(a.progressTrackColor, b.progressTrackColor)
			&& sameColor(a.progressFillColor, b.progressFillColor)
			&& sameColor(a.sliderTrackColor, b.sliderTrackColor)
			&& sameColor(a.sliderFillColor, b.sliderFillColor)
			&& sameColor(a.sliderThumbColor, b.sliderThumbColor)
			&& sameColor(a.textColor, b.textColor) && sameZero(a.fontSize, b.fontSize)
			&& sameZero(a.letterSpacing, b.letterSpacing) && sameZero(a.lineHeight, b.lineHeight)
			&& sameColor(a.textDecorationColor, b.textDecorationColor)
			&& sameColor(a.textMark, b.textMark);
	}
}

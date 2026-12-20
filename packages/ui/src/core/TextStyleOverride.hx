package haxeon.ui.core;

import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.Length;
import haxeon.ui.TextStyle;

/**
 * Sparse typography changes over the text style a widget inherits: a text's own (`Text.textStyle`), or a subtree's
 * (`DefaultTextStyle`).
 *
 * Null means inherit. A line height of zero is an explicit request for the paragraph engine's automatic line height;
 * it is therefore distinct from a null lineHeight. The size, letter spacing and line height are lengths: in ems they
 * count the font size the override lands on (the size and spacing, the inherited one; the line height, the size it
 * sets), in rems the root size. Two are equal when every field is.
 */
struct TextStyleOverride implements Equatable {
	/** The font family; null inherits it. */
	public final font:Null<FontFamily>;

	/** The size; null inherits it. */
	public final fontSize:Null<Length>;

	/** Extra space between letters; null inherits it. */
	public final letterSpacing:Null<Length>;

	/** The weight; null inherits it. */
	public final fontWeight:Null<FontWeight>;

	/** The slant; null inherits it. */
	public final fontStyle:Null<FontStyle>;

	/** How lines wrap; null inherits it. */
	public final wrap:Null<TextWrap>;

	/** How lines align; null inherits it. */
	public final alignment:Null<TextAlignment>;

	/** The distance between baselines, 0 for the font's own; null inherits it. */
	public final lineHeight:Null<Length>;

	/** Left to right or right to left; null inherits it. */
	public final direction:Null<TextDirection>;

	/** The text color; null inherits it. */
	public final color:Null<Color>;

	/** How many spaces a tab spans; null inherits it. */
	public final tabWidth:Null<Int>;

	/**
	 * Changes to the inherited text style; each argument left out is inherited. `text`, `paragraph` and `foreground`
	 * make the common ones.
	 */
	public function new(?font:FontFamily, ?fontSize:Length, ?letterSpacing:Length, ?fontWeight:FontWeight,
			?fontStyle:FontStyle, ?wrap:TextWrap, ?alignment:TextAlignment, ?lineHeight:Length,
			?direction:TextDirection, ?color:Color, ?tabWidth:Int) {
		if (fontSize != null && fontSize.amount <= 0.0) throw Exception("Text style override font size is invalid");
		if (lineHeight != null && lineHeight.amount < 0.0)
			throw Exception("Text style override line height is invalid");
		this.font = font;
		this.fontSize = fontSize;
		this.letterSpacing = letterSpacing;
		this.fontWeight = fontWeight;
		this.fontStyle = fontStyle;
		this.wrap = wrap;
		this.alignment = alignment;
		this.lineHeight = lineHeight;
		this.direction = direction;
		this.color = color;
		if (tabWidth != null && tabWidth < 0) throw Exception("Tab width cannot be negative");
		this.tabWidth = tabWidth;
	}

	/** Creates a text-only override without positional null placeholders. */
	public static function text(?fontSize:Length, ?letterSpacing:Length,
			?color:Color, ?font:FontFamily, ?fontWeight:FontWeight, ?fontStyle:FontStyle):TextStyleOverride
		return TextStyleOverride(font, fontSize, letterSpacing, fontWeight, fontStyle, null, null, null, null,
			color);

	/** Creates a paragraph-only override without positional null placeholders. */
	public static function paragraph(?wrap:TextWrap, ?alignment:TextAlignment,
			?lineHeight:Length, ?direction:TextDirection, ?tabWidth:Int):TextStyleOverride
		return TextStyleOverride(null, null, null, null, null, wrap, alignment, lineHeight, direction, null,
			tabWidth);

	/** Creates a foreground-only override. */
	public static function foreground(color:Color):TextStyleOverride
		return TextStyleOverride(null, null, null, null, null, null, null, null, null, color);

	/** Combines a parent override with a child override; child fields win. */
	public static function combine(parent:Null<TextStyleOverride>,
			child:Null<TextStyleOverride>):Null<TextStyleOverride> {
		if (parent == null)
			return child;
		if (child == null)
			return parent;
		return TextStyleOverride(child.font == null ? parent.font : child.font,
			child.fontSize == null ? parent.fontSize : child.fontSize,
			child.letterSpacing == null ? parent.letterSpacing : child.letterSpacing,
			child.fontWeight == null ? parent.fontWeight : child.fontWeight,
			child.fontStyle == null ? parent.fontStyle : child.fontStyle,
			child.wrap == null ? parent.wrap : child.wrap,
			child.alignment == null ? parent.alignment : child.alignment,
			child.lineHeight == null ? parent.lineHeight : child.lineHeight,
			child.direction == null ? parent.direction : child.direction,
			child.color == null ? parent.color : child.color,
			child.tabWidth == null ? parent.tabWidth : child.tabWidth);
	}

	/** Turns a complete text style into a local override. */
	public static function fromTextStyle(style:Null<TextStyle>):Null<TextStyleOverride> {
		if (style == null)
			return null;
		return TextStyleOverride(style.font, Length.px(style.fontSize), Length.px(style.letterSpacing),
			style.fontWeight, style.fontStyle);
	}

	/** Turns a complete paragraph style into a local override. */
	public static function fromParagraphStyle(style:Null<ParagraphStyle>):Null<TextStyleOverride> {
		if (style == null)
			return null;
		return TextStyleOverride(null, null, null, null, null, style.wrap, style.alignment,
			Length.px(style.lineHeight == null ? 0.0 : style.lineHeight), style.direction, null, style.tabWidth);
	}

	/**
	 * `base` with the font, size, letter spacing, weight and slant this sets: a size in ems counts `base`'s, a letter
	 * spacing in ems the size this gives, and a length in rems `rootSize` (`BuildContext.rootSize`).
	 */
	public function applyText(base:TextStyle, rootSize:Float):TextStyle {
		if (font == null && fontSize == null && letterSpacing == null && fontWeight == null && fontStyle == null)
			return base;
		var size = fontSize == null ? base.fontSize : fontSize.pixels(base.fontSize, rootSize);
		return TextStyle(size, font == null ? base.font : font,
			letterSpacing == null ? base.letterSpacing : letterSpacing.pixels(size, rootSize),
			fontWeight == null ? base.fontWeight : fontWeight, fontStyle == null ? base.fontStyle : fontStyle);
	}

	/**
	 * `base` with the wrapping, alignment, line height, direction and tab width this sets: a line height in ems counts
	 * `fontSize`, the size of the text it spaces, and one in rems `rootSize`.
	 */
	public function applyParagraph(base:ParagraphStyle, fontSize:Float, rootSize:Float):ParagraphStyle {
		if (wrap == null && alignment == null && lineHeight == null && direction == null && tabWidth == null)
			return base;
		var height = lineHeight == null ? 0.0 : lineHeight.pixels(fontSize, rootSize);
		return ParagraphStyle(wrap == null ? base.wrap : wrap, alignment == null ? base.alignment : alignment,
			lineHeight == null ? base.lineHeight : (height > 0.0 ? height : null),
			direction == null ? base.direction : direction, tabWidth == null ? base.tabWidth : tabWidth);
	}

	/** The style declarations this sets, for a style that passes them on to what it contains. */
	public function declarations():Array<haxeon.ui.style.StyleValue> {
		var result:Array<haxeon.ui.style.StyleValue> = [];
		if (font != null) result.push(haxeon.ui.style.StyleValue.font(font));
		if (fontSize != null) result.push(haxeon.ui.style.StyleValue.fontSize(fontSize.amount, fontSize.unit));
		if (letterSpacing != null)
			result.push(haxeon.ui.style.StyleValue.letterSpacing(letterSpacing.amount, letterSpacing.unit));
		if (fontWeight != null) result.push(haxeon.ui.style.StyleValue.fontWeight(fontWeight));
		if (fontStyle != null) result.push(haxeon.ui.style.StyleValue.fontStyle(fontStyle));
		if (wrap != null) result.push(haxeon.ui.style.StyleValue.textWrap(wrap));
		if (alignment != null) result.push(haxeon.ui.style.StyleValue.textAlignment(alignment));
		if (lineHeight != null) result.push(haxeon.ui.style.StyleValue.lineHeight(lineHeight.amount, lineHeight.unit));
		if (direction != null) result.push(haxeon.ui.style.StyleValue.textDirection(direction));
		if (color != null) result.push(haxeon.ui.style.StyleValue.textColor(color));
		if (tabWidth != null) result.push(haxeon.ui.style.StyleValue.tabWidth(tabWidth));
		return result;
	}
}

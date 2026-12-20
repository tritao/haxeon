package haxeon.canvas;

import haxeon.canvas.FontCollection.FontFamily;

import nativekit.ffi.NativeKitCanvas;

/** Semantic font and inline-spacing inputs shared by all NativeKit text APIs. */
struct TextStyle implements Hashable {
	/** The font family. */
	public final font:FontFamily;
	/** The size, in logical pixels. */
	public final fontSize:Float;
	/** Extra space between letters, in logical pixels. */
	public final letterSpacing:Float;
	/** The weight; the family's nearest face is used. */
	public final fontWeight:FontWeight;
	/** The slant; the family's nearest face is used. */
	public final fontStyle:FontStyle;

	/** A text style. */
	public function new(fontSize:Float = 16.0, font:FontFamily = FontFamily.Default,
			letterSpacing:Float = 0.0, ?fontWeight:FontWeight, fontStyle:FontStyle = FontStyle.Normal) {
		if (fontSize <= 0.0 || fontSize.isNaN() || letterSpacing.isNaN())
			throw Exception("Text style values are invalid");
		this.font = font;
		this.fontSize = fontSize;
		this.letterSpacing = letterSpacing;
		this.fontWeight = fontWeight == null ? FontWeight.Regular : fontWeight;
		this.fontStyle = fontStyle;
	}

	/** A copy with `fontSize` set to `value`. */
	public function withFontSize(value:Float):TextStyle
		return TextStyle(value, font, letterSpacing, fontWeight, fontStyle);

	/** A copy with `letterSpacing` set to `value`. */
	public function withLetterSpacing(value:Float):TextStyle
		return TextStyle(fontSize, font, value, fontWeight, fontStyle);

	/** A copy with `fontWeight` set to `value`. */
	public function withFontWeight(value:FontWeight):TextStyle
		return TextStyle(fontSize, font, letterSpacing, value, fontStyle);

	/** A copy with `fontStyle` set to `value`. */
	public function withFontStyle(value:FontStyle):TextStyle
		return TextStyle(fontSize, font, letterSpacing, fontWeight, value);
}

/** Semantic paragraph inputs shared by all NativeKit text APIs. */
struct ParagraphStyle implements Hashable {
	/** How lines break. */
	public final wrap:TextWrap;
	/** How lines align. */
	public final alignment:TextAlignment;
	/** The distance between baselines, in logical pixels; the font's when null. */
	public final lineHeight:Null<Float>;
	/** The base text direction. */
	public final direction:TextDirection;
	/** Tab stops in space advances; zero preserves the shaper default. */
	public final tabWidth:Int;

	/** A paragraph style. */
	public function new(wrap:TextWrap = TextWrap.WordCharacter,
			alignment:TextAlignment = TextAlignment.Start, lineHeight:Null<Float> = null,
			direction:TextDirection = TextDirection.Auto, tabWidth:Int = 0) {
		this.wrap = wrap;
		this.alignment = alignment;
		this.lineHeight = lineHeight;
		this.direction = direction;
		this.tabWidth = tabWidth;
	}

	/** A copy with `wrap` set to `value`. */
	public function withWrap(value:TextWrap):ParagraphStyle
		return ParagraphStyle(value, alignment, lineHeight, direction, tabWidth);

	/** A copy with `alignment` set to `value`. */
	public function withAlignment(value:TextAlignment):ParagraphStyle
		return ParagraphStyle(wrap, value, lineHeight, direction, tabWidth);

	/** A copy with `lineHeight` set to `value`. */
	public function withLineHeight(value:Null<Float>):ParagraphStyle
		return ParagraphStyle(wrap, alignment, value, direction, tabWidth);

	/** A copy with `direction` set to `value`. */
	public function withDirection(value:TextDirection):ParagraphStyle
		return ParagraphStyle(wrap, alignment, lineHeight, value, tabWidth);

	/** A copy with the tab width set to `value` spaces. */
	public function withTabWidth(value:Int):ParagraphStyle
		return ParagraphStyle(wrap, alignment, lineHeight, direction, value);
}

/** The lines a paint run draws with its glyphs; combine them with `|`. */
abstract TextDecorationLine(Int) {
	/** No line. */
	public static final None = TextDecorationLine(0);
	/** A line under the glyphs, where their faces put underlines. */
	public static final Underline = TextDecorationLine(NativeKitCanvas.CanvasTextPaintFlag.Underline.rawValue);
	/** A line through the glyphs, where their faces put strikeouts. */
	public static final Strikethrough =
		TextDecorationLine(NativeKitCanvas.CanvasTextPaintFlag.Strikethrough.rawValue);

	inline function new(bits:Int)
		this = bits;

	/** Both lines' bits. */
	@:op(A | B)
	public inline function with(other:TextDecorationLine):TextDecorationLine
		return TextDecorationLine(this | other.bits);

	/** Whether this draws every line `other` draws. */
	public inline function has(other:TextDecorationLine):Bool
		return this & other.bits == other.bits;

	/** The nkcanvas_text_paint_flags bits. */
	public var bits:Int {
		inline get return this;
	}

}

/**
 * How a paint run paints its glyphs: their color, lines under or through them, and a mark behind them. Immutable, so
 * runs share one: make a highlighter's paints once, not one for each run.
 */
class TextPaint {
	/** The glyphs' color, or null for the layout's. */
	public final color:Null<Color>;
	/** The lines drawn with the glyphs. */
	public final decoration:TextDecorationLine;
	/** The lines' color, or null for the glyphs'. */
	public final decorationColor:Null<Color>;
	/** A solid mark behind the glyphs, the height of their line, or null for none. */
	public final mark:Null<Color>;

	/** Paints glyphs with `color`, `decoration` lines in `decorationColor`, and a `mark` behind them. */
	public function new(?color:Color, ?decoration:TextDecorationLine, ?decorationColor:Color, ?mark:Color) {
		this.color = color;
		this.decoration = decoration == null ? TextDecorationLine.None : decoration;
		this.decorationColor = decorationColor;
		this.mark = mark;
	}

	/** A paint that only colors glyphs. */
	public static function colored(color:Color):TextPaint
		return TextPaint(color);

	/** Whether `other` paints the same way. */
	public function same(other:TextPaint):Bool
		return this == other || (decoration.bits == other.decoration.bits && std.Equality.equals(color, other.color)
			&& std.Equality.equals(decorationColor, other.decorationColor) && std.Equality.equals(mark, other.mark));
}

/**
 * An immutable half-open code point range painted over a retained layout's shaped glyphs with a `TextPaint`. Painting
 * never shapes the text again.
 */
class TextPaintRun {
	/** The first character painted. */
	public final start:Int;
	/** The character after the last. */
	public final end:Int;
	/** How they are painted. */
	public final paint:TextPaint;

	/** Paints the characters from `start` to `end` with `paint`. */
	public function new(start:Int, end:Int, paint:TextPaint) {
		if (start < 0 || end <= start)
			throw Exception("Text paint runs require a nonempty range");
		this.start = start;
		this.end = end;
		this.paint = paint;
	}

	/** The same paint over `start` to `end`. */
	public function withRange(start:Int, end:Int):TextPaintRun
		return TextPaintRun(start, end, paint);

	/** Whether `other` paints the same way, whatever its range. */
	public inline function samePaint(other:TextPaintRun):Bool
		return paint.same(other.paint);
}

/**
 * An immutable half-open code point range shaped with its own font, size, weight, slant and letter spacing, or an
 * inline object. A text's shaping runs cover it in order, and text neighbours of equal style shape as one; the
 * paragraph style applies to them all.
 */
class TextShapingRun {
	/** The first character shaped with `style`. */
	public final start:Int;
	/** The character after the last. */
	public final end:Int;
	/** What the range is shaped with; for an object, the text it centres on when nothing is beside it. */
	public final style:TextStyle;
	/**
	 * For an inline object, the box it takes in the line, both positive; zero for text. An object covers one character,
	 * U+FFFC, sits centred on the text beside it, and draws nothing: its owner draws into the box its range reports.
	 */
	public final objectWidth:Float;
	/** For an inline object, the height of its box; zero for text. */
	public final objectHeight:Float;

	/**
	 * Shapes the characters from `start` to `end` with `style`; only an empty text's one run is empty. With an object
	 * size, the run is an inline object of one character.
	 */
	public function new(start:Int, end:Int, style:TextStyle, objectWidth = 0.0, objectHeight = 0.0) {
		if (start < 0 || end < start)
			throw Exception("Text shaping runs require a range");
		if (objectWidth != 0.0 || objectHeight != 0.0) {
			if (!(objectWidth > 0.0 && objectHeight > 0.0 && Math.isFinite(objectWidth) && Math.isFinite(objectHeight)))
				throw Exception("An inline object requires a positive, finite size");
			if (end != start + 1)
				throw Exception("An inline object covers one character");
		}
		this.start = start;
		this.end = end;
		this.style = style;
		this.objectWidth = objectWidth;
		this.objectHeight = objectHeight;
	}

	/** Whether this run is an inline object. */
	public inline function isObject():Bool
		return objectWidth > 0.0;

	/** The same style, or object, over `start` to `end`. */
	public function withRange(start:Int, end:Int):TextShapingRun
		return TextShapingRun(start, end, style, objectWidth, objectHeight);

	/** Whether `other` shapes the same range the same way. */
	public function same(other:TextShapingRun):Bool
		return start == other.start && end == other.end && style == other.style && objectWidth == other.objectWidth
			&& objectHeight == other.objectHeight;
}

/**
 * A font weight, from 100 to 900 as CSS numbers them. The named weights cover the usual faces; `new FontWeight(550)`
 * gives any other, which the engines match to the nearest face in steps of 100 until variable fonts.
 */
abstract FontWeight(Int) to Int {
	/** 100. */
	public static final Thin = FontWeight(100);
	/** 200. */
	public static final ExtraLight = FontWeight(200);
	/** 300. */
	public static final Light = FontWeight(300);
	/** 400, the default. */
	public static final Regular = FontWeight(400);
	/** 500. */
	public static final Medium = FontWeight(500);
	/** 600. */
	public static final SemiBold = FontWeight(600);
	/** 700. */
	public static final Bold = FontWeight(700);
	/** 800. */
	public static final ExtraBold = FontWeight(800);
	/** 900. */
	public static final Black = FontWeight(900);

	/** The weight `value`, from 100 to 900. */
	public inline function new(value:Int) {
		if (value < 100 || value > 900) throw Exception("Font weight must be from 100 to 900");
		this = value;
	}

	/** Its number. */
	public var value:Int {
		inline get return this;
	}

}

/** The slant of a text style's face. */
typedef FontStyle = NativeKitCanvas.CanvasFontStyle;

/** Horizontal alignment of paragraph lines. */
typedef TextAlignment = NativeKitCanvas.CanvasTextAlignment;

/** Base direction requested for a paragraph. */
typedef TextDirection = NativeKitCanvas.CanvasTextDirection;

/** Paragraph line-breaking policy. */
typedef TextWrap = NativeKitCanvas.CanvasTextWrap;

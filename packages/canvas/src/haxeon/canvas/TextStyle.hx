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
			throw new Exception("Text style values are invalid");
		this.font = font;
		this.fontSize = fontSize;
		this.letterSpacing = letterSpacing;
		this.fontWeight = fontWeight == null ? FontWeight.Regular : fontWeight;
		this.fontStyle = fontStyle;
	}

	/** A copy with `fontSize` set to `value`. */
	public function withFontSize(value:Float):TextStyle
		return new TextStyle(value, font, letterSpacing, fontWeight, fontStyle);

	/** A copy with `letterSpacing` set to `value`. */
	public function withLetterSpacing(value:Float):TextStyle
		return new TextStyle(fontSize, font, value, fontWeight, fontStyle);

	/** A copy with `fontWeight` set to `value`. */
	public function withFontWeight(value:FontWeight):TextStyle
		return new TextStyle(fontSize, font, letterSpacing, value, fontStyle);

	/** A copy with `fontStyle` set to `value`. */
	public function withFontStyle(value:FontStyle):TextStyle
		return new TextStyle(fontSize, font, letterSpacing, fontWeight, value);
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
		return new ParagraphStyle(value, alignment, lineHeight, direction, tabWidth);

	/** A copy with `alignment` set to `value`. */
	public function withAlignment(value:TextAlignment):ParagraphStyle
		return new ParagraphStyle(wrap, value, lineHeight, direction, tabWidth);

	/** A copy with `lineHeight` set to `value`. */
	public function withLineHeight(value:Null<Float>):ParagraphStyle
		return new ParagraphStyle(wrap, alignment, value, direction, tabWidth);

	/** A copy with `direction` set to `value`. */
	public function withDirection(value:TextDirection):ParagraphStyle
		return new ParagraphStyle(wrap, alignment, lineHeight, value, tabWidth);

	/** A copy with the tab width set to `value` spaces. */
	public function withTabWidth(value:Int):ParagraphStyle
		return new ParagraphStyle(wrap, alignment, lineHeight, direction, value);
}

/** Immutable half-open codepoint range overriding a retained layout's foreground. */
class TextColorRange {
	/** The first character colored. */
	public final start:Int;
	/** The character after the last. */
	public final end:Int;
	/** Their color. */
	public final color:Color;

	/** Colors the characters from `start` to `end`. */
	public function new(start:Int, end:Int, color:Color) {
		if (start < 0 || end <= start)
			throw new Exception("Text color ranges require a nonempty range");
		this.start = start;
		this.end = end;
		this.color = color;
	}

	@:allow(haxeon.canvas.TextLayout)
	private function nativeValue():nkcanvas_text_color_range {
		var result = new nkcanvas_text_color_range();
		result.set_start(start);
		result.set_end(end);
		result.set_color(color.nativeValue());
		return result;
	}
}

/**
 * A font weight, from 100 to 900 as CSS numbers them. The named weights cover the usual faces; `new FontWeight(550)`
 * gives any other, which the engines match to the nearest face in steps of 100 until variable fonts.
 */
abstract FontWeight(Int) to Int {
	/** 100. */
	public static final Thin = new FontWeight(100);
	/** 200. */
	public static final ExtraLight = new FontWeight(200);
	/** 300. */
	public static final Light = new FontWeight(300);
	/** 400, the default. */
	public static final Regular = new FontWeight(400);
	/** 500. */
	public static final Medium = new FontWeight(500);
	/** 600. */
	public static final SemiBold = new FontWeight(600);
	/** 700. */
	public static final Bold = new FontWeight(700);
	/** 800. */
	public static final ExtraBold = new FontWeight(800);
	/** 900. */
	public static final Black = new FontWeight(900);

	/** The weight `value`, from 100 to 900. */
	public inline function new(value:Int) {
		if (value < 100 || value > 900) throw new Exception("Font weight must be from 100 to 900");
		this = value;
	}

	/** Its number. */
	public var value(get, never):Int;

	inline function get_value():Int
		return this;
}

/** The slant of a text style's face. */
typedef FontStyle = NativeKitCanvas.CanvasFontStyle;

/** Horizontal alignment of paragraph lines. */
typedef TextAlignment = NativeKitCanvas.CanvasTextAlignment;

/** Base direction requested for a paragraph. */
typedef TextDirection = NativeKitCanvas.CanvasTextDirection;

/** Paragraph line-breaking policy. */
typedef TextWrap = NativeKitCanvas.CanvasTextWrap;

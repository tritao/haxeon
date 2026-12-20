package haxeon.ui.style;

import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.TextStyle.FontStyle;
import haxeon.ui.TextStyle.TextAlignment;
import haxeon.ui.TextStyle.TextDecorationLine;
import haxeon.ui.TextStyle.TextDirection;
import haxeon.ui.TextStyle.TextWrap;

/**
 * The numbers the text properties of a computed style store their enums as (`StyleProperty.Font`, `FontStyle`,
 * `TextWrap`, `TextAlignment`, `TextDirection`), so they take the integer path of the cascade. Each is the enum's
 * position; a span's lines (`TextDecorationLine`) are their bits.
 */
class TextCodes {
	/** The number of `value`. */
	public static function font(value:FontFamily):Int
		return switch value {
			case FontFamily.Default: 0;
			case FontFamily.Emoji: 1;
			case FontFamily.Monospace: 2;
		};

	/** The font family numbered `code`. */
	public static function fontOf(code:Int):FontFamily
		return switch code {
			case 1: FontFamily.Emoji;
			case 2: FontFamily.Monospace;
			case _: FontFamily.Default;
		};

	/** The number of `value`. */
	public static function fontStyle(value:FontStyle):Int
		return switch value {
			case FontStyle.Normal: 0;
			case FontStyle.Italic: 1;
		};

	/** The slant numbered `code`. */
	public static function fontStyleOf(code:Int):FontStyle
		return code == 1 ? FontStyle.Italic : FontStyle.Normal;

	/** The number of `value`: its bits. */
	public static inline function decorationLine(value:TextDecorationLine):Int
		return value.bits;

	/** The lines numbered `code`. */
	public static function decorationLineOf(code:Int):TextDecorationLine {
		var lines = TextDecorationLine.None;
		if (code & TextDecorationLine.Underline.bits != 0) lines = lines.with(TextDecorationLine.Underline);
		if (code & TextDecorationLine.Strikethrough.bits != 0) lines = lines.with(TextDecorationLine.Strikethrough);
		return lines;
	}

	/** The number of `value`. */
	public static function wrap(value:TextWrap):Int
		return switch value {
			case TextWrap.None: 0;
			case TextWrap.Word: 1;
			case TextWrap.WordCharacter: 2;
		};

	/** The wrapping numbered `code`. */
	public static function wrapOf(code:Int):TextWrap
		return switch code {
			case 0: TextWrap.None;
			case 1: TextWrap.Word;
			case _: TextWrap.WordCharacter;
		};

	/** The number of `value`. */
	public static function alignment(value:TextAlignment):Int
		return switch value {
			case TextAlignment.Start: 0;
			case TextAlignment.Center: 1;
			case TextAlignment.End: 2;
		};

	/** The alignment numbered `code`. */
	public static function alignmentOf(code:Int):TextAlignment
		return switch code {
			case 1: TextAlignment.Center;
			case 2: TextAlignment.End;
			case _: TextAlignment.Start;
		};

	/** The number of `value`. */
	public static function direction(value:TextDirection):Int
		return switch value {
			case TextDirection.Auto: 0;
			case TextDirection.Ltr: 1;
			case TextDirection.Rtl: 2;
		};

	/** The direction numbered `code`. */
	public static function directionOf(code:Int):TextDirection
		return switch code {
			case 1: TextDirection.Ltr;
			case 2: TextDirection.Rtl;
			case _: TextDirection.Auto;
		};
}

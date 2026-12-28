package haxeon.ui.hxon;

import haxeon.ui.Color;
import haxeon.ui.TextStyle.TextPaint;
import haxeon.ui.TextStyle.TextPaintRun;
import std.schema.HxonCodeIndex;

/** The syntax colors of HXON text, mixed from the colors of the view that shows it. */
class HxonCodeColors {
	/**
	 * How to paint the codepoints of `index`'s text from `start` up to `end`, for a `TextField`'s `paintRunProvider`: comments
	 * lean towards `muted`, names and references towards `accent`, and what no run covers stays `foreground`.
	 */
	public static function runs(index:HxonCodeIndex, start:Int, end:Int, foreground:Color, muted:Color,
			accent:Color):Array<TextPaintRun> {
		final found:Array<TextPaintRun> = [];
		for (token in index.tokensIn(start, end)) {
			final color = switch token.kind {
				case Comment: blend(foreground, muted, 0.88);
				case Declaration: blend(foreground, accent, 0.68);
				case Field: blend(foreground, accent, 0.25);
				case Id, Reference: blend(foreground, accent, 0.83);
				case StringValue: blend(foreground, Color.rgba(0.42, 0.62, 0.35, 1.0), 0.55);
				case NumberValue, Literal: blend(foreground, Color.rgba(0.7, 0.45, 0.3, 1.0), 0.54);
				case Unit: blend(foreground, muted, 0.6);
				case Symbol: null;
			};
			if (color != null)
				found.push(TextPaintRun(token.start.max(start), token.end.min(end), TextPaint(color)));
		}
		return found;
	}

	static function blend(base:Color, tint:Color, weight:Float):Color
		return Color.rgba(tint.red, tint.green, tint.blue, weight).compositeOver(base);
}

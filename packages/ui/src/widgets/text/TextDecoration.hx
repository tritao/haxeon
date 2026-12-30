package haxeon.ui.widgets.text;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.Path.PathBuilder;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout.TextPosition;

/** Immutable decoration in absolute document codepoint coordinates. */
class TextDecoration {
	/** Where it starts, in document codepoints. */
	public final start:Int;

	/** Where it ends, in document codepoints. */
	public final end:Int;

	/** Its color. */
	public final color:Color;

	/** How it is drawn. */
	public final kind:TextDecorationKind;

	/** A decoration of the text from `start` to `end`. */
	public function new(start:Int, end:Int, color:Color, kind:TextDecorationKind) {
		if (start < 0 || end < start || kind == null)
			throw Exception("Text decoration arguments are invalid");
		if (start == end && kind != WholeLineBackground)
			throw Exception("Only a whole-line decoration may have an empty range");
		this.start = start;
		this.end = end;
		this.color = color;
		this.kind = kind;
	}

	/** Reuses shaped range geometry, merging adjacent grapheme rectangles. */
	public function rectangles(layout:TextEditorLayout, minY:Float, maxY:Float):Array<Rect> {
		var rects:Array<Rect> = [];
		if (start == end) {
			var caret = layout.caretAt(start, 0);
			var top = caret.y + caret.ascender.min(caret.descender);
			var height = (caret.descender - caret.ascender).abs();
			if (top + height > minY && top < maxY)
				rects.push(Rect(0.0, top, layout.width, height.max(1.0)));
		} else if (kind == WholeLineBackground) {
			for (rect in layout.wholeLineRects(start, end, minY, maxY))
				rects.push(rect);
		} else {
			var underline = (kind == Underline
				|| kind == WavyUnderline) ? layout.underlineRects(start, end, minY, maxY) : null;
			if (underline != null)
				return underline;
			for (rect in layout.selectionRangeRects(TextPosition(start, 0),
				TextPosition(end, 0), minY, maxY)) {
				rects.push(Rect(rect.x, rect.y, rect.width, rect.height));
			}
		}
		rects.sort((a, b) -> {
			if (a.y < b.y) return -1;
			if (a.y > b.y) return 1;
			return a.x < b.x ? -1 : a.x > b.x ? 1 : 0;
		});
		var merged:Array<Rect> = [];
		for (rect in rects) {
			if (rect.width <= 0.0 || rect.height <= 0.0)
				continue;
			var previous = merged.length == 0 ? null : merged[merged.length - 1];
			if (previous != null && (previous.y - rect.y).abs() < 0.01
				&& (previous.height - rect.height).abs() < 0.01 && rect.x <= previous.x + previous.width + 0.01) {
				merged[merged.length - 1] = Rect(previous.x, previous.y,
					(previous.x + previous.width).max(rect.x + rect.width) - previous.x,
					previous.height);
			}
			else {
				merged.push(rect);
			}
		}
		return merged;
	}

	/** Clips horizontal work to the viewport, including the wavy path's segment count. */
	public function paint(canvas:Canvas, rects:Array<Rect>, minX:Float, maxX:Float):Void {
		for (rect in rects) {
			var left = minX.max(rect.x);
			var right = maxX.min(rect.x + rect.width);
			if (right <= left)
				continue;
			switch kind {
				case Background, WholeLineBackground:
					canvas.fillRectIfPositive(Rect(left, rect.y, right - left, rect.height), color);
				case Underline:
					canvas.fillRectIfPositive(Rect(left, rect.y + rect.height - 1.0,
						right - left, 1.0), color);
				case WavyUnderline:
					var baseline = rect.y + rect.height - 2.0;
					// Only a whole underline is kept in the canvas cache: a clipped one changes width as the view scrolls
					// sideways, which would churn cached widths.
					var whole = left == rect.x && right == rect.x + rect.width;
					canvas.save();
					canvas.translate(left, baseline);
					canvas.strokeWavyUnderline(right - left, color, whole, buildWavyPath);
					canvas.restore();
			}
		}
	}

	/** Segments of 3 px, alternately above and below the baseline, from x = 0 to `width`. */
	static function buildWavyPath(path:PathBuilder, width:Float):PathBuilder {
		path.moveTo(0.0, 0.0);
		var x = 0.0;
		var direction = 1.0;
		while (x < width) {
			var endX = width.min(x + 3.0);
			path.quadraticTo((x + endX) * 0.5, direction * 2.0, endX, 0.0);
			direction = -direction;
			x = endX;
		}
		return path;
	}
}

/** Geometry decorations applied behind or above retained text. */
enum TextDecorationKind {
	/** A fill behind the range, as a search match is marked. */
	Background;
	/** A fill across the whole lines the range is on, as the current line is marked. */
	WholeLineBackground;
	/** A straight line under the range. */
	Underline;
	/** A wavy line under the range, as a spelling or compile error is marked. */
	WavyUnderline;
}

/** Inline ghost annotation inserted mid-line into the editor layout (e.g. LSP type and parameter inlay hints). */
struct TextInlineHint implements Equatable {
	/** Document codepoint offset where the inline hint is inserted. */
	public final offset:Int;
	/** Display text for the inline pill (e.g. `: Cell` or `row:`). */
	public final text:String;
	/** Foreground color of the hint text. */
	public final color:Color;
	/** Pill background fill color (alpha 0 draws bare ghost text). */
	public final background:Color;
	/** Whether to add extra visual breathing room before the pill. */
	public final paddingLeft:Bool = false;
	/** Whether to add extra visual breathing room after the pill. */
	public final paddingRight:Bool = false;
	/** Optional caller-defined target identifier for interactive inline hints (e.g. Ctrl+Click navigation). */
	public final targetId:Int = -1;
}

/** Collapsed code-folding range in 0-based logical line coordinates (`startLine` stays visible; lines `startLine + 1 ... endLine + 1` are hidden). */
struct TextFoldRange implements Equatable {
	/** 0-based logical line index of the fold header (remains visible with an inline `…` pill). */
	public final startLine:Int;

	/** 0-based logical line index of the last hidden line (inclusive; must be greater than `startLine`). */
	public final endLine:Int;
}

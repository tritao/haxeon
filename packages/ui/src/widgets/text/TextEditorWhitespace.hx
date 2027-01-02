package haxeon.ui.widgets.text;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.Path.PathBuilder;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.widgets.text.TextEditorLayout.VisibleSegment;
import haxeon.ui.widgets.text.TextEditorState.TextSelection;

/**
 * Paint-only renderer for invisible whitespace markers (spaces, tabs, and line breaks).
 * Keeps source offsets and shaping untouched.
 */
internal class TextEditorWhitespace {
	// Reused across paints so visible whitespace markers do not allocate PathBuilders each frame.
	static final scratchDots:Array<PathBuilder> = [PathBuilder(), PathBuilder()];
	static final scratchArrows:Array<PathBuilder> = [PathBuilder(), PathBuilder()];
	static final scratchDotCounts:Array<Int> = [0, 0];
	static final scratchArrowCounts:Array<Int> = [0, 0];

	static function clearScratch():Void {
		scratchDots[0].clear();
		scratchDots[1].clear();
		scratchArrows[0].clear();
		scratchArrows[1].clear();
		scratchDotCounts[0] = 0;
		scratchDotCounts[1] = 0;
		scratchArrowCounts[0] = 0;
		scratchArrowCounts[1] = 0;
	}

	/** Renders visible whitespace markers across `[minY, maxY]` and `[minX, maxX]`. */
	internal static function paint(owner:TextEditorLayout, canvas:Canvas, mode:String,
			selections:Array<TextSelection>, color:Color, selectedColor:Color,
			minY:Float, maxY:Float, minX:Float, maxX:Float):Void {
		if (mode == "off")
			return;
		var merged = mergeSelectionRanges(selections);
		if (mode != "all" && merged.length == 0)
			return;

		var fontSize = owner.textStyle.fontSize;
		var docLength = owner.offsets.codepointCount;
		clearScratch();
		defer clearScratch();
		var dots = scratchDots;
		var arrows = scratchArrows;
		var dotCounts = scratchDotCounts;
		var arrowCounts = scratchArrowCounts;
		var rangeIndex = 0;
		var probeLeft = minX.max(0.0);
		var probeRight = maxX.min(owner.map.summary().width.max(owner.width));
		if (probeRight < probeLeft)
			probeRight = probeLeft;

		for (visible in owner.visibleSegments(minY, maxY)) {
			rangeIndex = paintSegment(visible, mode, merged, rangeIndex, fontSize, docLength,
				minY, maxY, minX, maxX, probeLeft, probeRight, dots, arrows, dotCounts, arrowCounts);
		}
		flushPaths(canvas, dots, arrows, dotCounts, arrowCounts, color, selectedColor, fontSize);
	}

	static function mergeSelectionRanges(selections:Array<TextSelection>):Array<{start:Int, end:Int}> {
		var ranges = [
			for (selection in selections)
				if (selection.anchor != selection.focus)
				{
					start: selection.anchor.min(selection.focus),
					end: selection.anchor.max(selection.focus)
				}
		];
		ranges.sort((a, b) -> std.Comparison.compare(a.start, b.start));
		var merged:Array<{start:Int, end:Int}> = [];
		for (range in ranges) {
			if (merged.length > 0 && merged[merged.length - 1].end >= range.start)
				merged[merged.length - 1].end = merged[merged.length - 1].end.max(range.end);
			else
				merged.push(range);
		}
		return merged;
	}

	static function paintSegment(visible:VisibleSegment, mode:String,
			merged:Array<{start:Int, end:Int}>, rangeIndex:Int, fontSize:Float, docLength:Int,
			minY:Float, maxY:Float, minX:Float, maxX:Float, probeLeft:Float, probeRight:Float,
			dots:Array<PathBuilder>, arrows:Array<PathBuilder>,
			dotCounts:Array<Int>, arrowCounts:Array<Int>):Int {
		var segment = visible.segment;
		var segLayout = visible.layout;
		var proj = segment.inlayProjection;
		var visibleTop = (minY - visible.top).max(0.0);
		var visibleBottom = (visible.bottom - visible.top).min(maxY - visible.top);
		var a = segLayout.hitTest(probeLeft, visibleTop).offset;
		var b = segLayout.hitTest(probeRight, visibleTop).offset;
		var c = segLayout.hitTest(probeLeft, visibleTop.max(visibleBottom - 0.01)).offset;
		var d = segLayout.hitTest(probeRight, visibleTop.max(visibleBottom - 0.01)).offset;
		if (proj != null) {
			a = proj.visualToDoc(a);
			b = proj.visualToDoc(b);
			c = proj.visualToDoc(c);
			d = proj.visualToDoc(d);
		}
		var first = (a.min(b).min(c.min(d)) - 2).max(0);
		var last = segment.characters.min(a.max(b).max(c.max(d)) + 2);
		var drewTrailingBreak = false;

		for (token in segment.whitespaceTokens(TextEditorLayout.rawSegmentText(segment, segLayout))) {
			if (token.end <= first)
				continue;
			if (token.start >= last)
				break;
			if (token.kind == 2 && mode != "all")
				continue;
			var absolute = visible.start + token.start;
			while (rangeIndex < merged.length && merged[rangeIndex].end <= absolute)
				rangeIndex++;
			var selected = rangeIndex < merged.length
				&& merged[rangeIndex].start < visible.start + token.end;
			if (mode != "all" && !selected)
				continue;
			if (token.kind == 2 && token.end == segment.characters)
				drewTrailingBreak = true;
			emitTokenGlyph(visible, token, selected, fontSize, minY, maxY, minX, maxX,
				dots, arrows, dotCounts, arrowCounts);
		}

		// Each logical line ending with a newline (`breaks == 1` and not EOF) also gets a line-break glyph in "all" mode.
		if (mode == "all" && !drewTrailingBreak && segment.breaks == 1 && visible.end < docLength) {
			var absolute = visible.end;
			while (rangeIndex < merged.length && merged[rangeIndex].end <= absolute)
				rangeIndex++;
			var selected = rangeIndex < merged.length && merged[rangeIndex].start < absolute + 1;
			emitTrailingBreak(visible, selected, fontSize, minY, maxY, minX, maxX, arrows, arrowCounts);
		}
		return rangeIndex;
	}

	static function emitTokenGlyph(visible:VisibleSegment, token:{start:Int, end:Int, kind:Int},
			selected:Bool, fontSize:Float, minY:Float, maxY:Float, minX:Float, maxX:Float,
			dots:Array<PathBuilder>, arrows:Array<PathBuilder>,
			dotCounts:Array<Int>, arrowCounts:Array<Int>):Void {
		var segLayout = visible.layout;
		var proj = visible.segment.inlayProjection;
		var visStart = proj != null ? proj.docToVisual(token.start, true) : token.start;
		var visEnd = proj != null ? proj.docToVisual(token.end, false) : token.end;
		var caret = TextEditorLayout.segmentCaretAt(segLayout, visStart, 0);
		var top = visible.top + caret.y + caret.ascender.min(caret.descender);
		var height = (caret.descender - caret.ascender).abs();
		var left = caret.x;
		var right = caret.x;
		if (token.kind == 2) {
			var rects = segLayout.selectionRects(TextPosition(visStart, 0), TextPosition(visEnd, 0));
			if (rects.length == 0)
				return;
			left = rects[0].x;
			right = left + (fontSize * 0.6).max(7.0);
		} else {
			var endCaret = TextEditorLayout.segmentCaretAt(segLayout, visEnd, 0);
			left = caret.x.min(endCaret.x);
			right = caret.x.max(endCaret.x);
		}
		if (top + height <= minY || top >= maxY || right < minX || left > maxX)
			return;
		var target = selected ? 1 : 0;
		var y = top + height * 0.55;
		if (token.kind == 0) {
			var diameter = (fontSize * 0.1).max(1.2);
			dots[target].roundRect((left + right - diameter) / 2, y - diameter / 2, diameter,
				diameter, diameter / 2);
			dotCounts[target]++;
			return;
		}
		var padding = token.kind == 2 ? 0.0 : ((right - left) * 0.15).min(2.0);
		var from = left + padding;
		var to = right - padding;
		if (token.kind == 1) {
			var markerWidth = (to - from).min(fontSize * 0.5);
			var center = (left + right) / 2;
			from = center - markerWidth / 2;
			to = center + markerWidth / 2;
		}
		var size = (fontSize * (token.kind == 2 ? 0.2 : 0.14)).min((to - from) * 0.3);
		if (size <= 0.0)
			return;
		var path = arrows[target];
		if (token.kind == 2) {
			path.moveTo(to, y - fontSize * 0.4).lineTo(to, y).lineTo(from, y);
			path.moveTo(from + size, y - size).lineTo(from, y).lineTo(from + size, y + size);
		} else {
			path.moveTo(from, y).lineTo(to, y);
			path.moveTo(to - size, y - size).lineTo(to, y).lineTo(to - size, y + size);
		}
		arrowCounts[target]++;
	}

	static function emitTrailingBreak(visible:VisibleSegment, selected:Bool, fontSize:Float,
			minY:Float, maxY:Float, minX:Float, maxX:Float,
			arrows:Array<PathBuilder>, arrowCounts:Array<Int>):Void {
		var proj = visible.segment.inlayProjection;
		var eolPos = proj != null ? proj.projectedLength : visible.segment.characters;
		var caret = TextEditorLayout.segmentCaretAt(visible.layout, eolPos, 0);
		var top = visible.top + caret.y + caret.ascender.min(caret.descender);
		var height = (caret.descender - caret.ascender).abs();
		var left = caret.x;
		var right = left + (fontSize * 0.6).max(7.0);
		if (top + height <= minY || top >= maxY || right < minX || left > maxX)
			return;
		var target = selected ? 1 : 0;
		var y = top + height * 0.55;
		var size = (fontSize * 0.2).min((right - left) * 0.3);
		if (size <= 0.0)
			return;
		var path = arrows[target];
		path.moveTo(right, y - fontSize * 0.4).lineTo(right, y).lineTo(left, y);
		path.moveTo(left + size, y - size).lineTo(left, y).lineTo(left + size, y + size);
		arrowCounts[target]++;
	}

	static function flushPaths(canvas:Canvas, dots:Array<PathBuilder>, arrows:Array<PathBuilder>,
			dotCounts:Array<Int>, arrowCounts:Array<Int>, color:Color, selectedColor:Color,
			fontSize:Float):Void {
		for (index in 0...2) {
			var ink = index == 1 ? selectedColor : color;
			if (dotCounts[index] > 0)
				canvas.fillTransient(dots[index].build(), ink);
			if (arrowCounts[index] > 0)
				canvas.strokeTransient(arrows[index].build(), ink, (fontSize / 18.0).max(0.7));
		}
	}
}

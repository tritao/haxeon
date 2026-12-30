package haxeon.ui.widgets.text;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextMetrics;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.text.TextDecoration.TextFoldRange;
import haxeon.ui.widgets.text.TextEditorLayout.VisibleSegment;

/**
 * Manages normalized collapsed code-folding ranges, hidden-line synchronization
 * on `SegmentMap`, and the cached inline `…` pill painted at folded headers.
 */
@:access(haxeon.ui.widgets.text.TextEditorLayout)
internal class TextEditorFolding implements Disposable {
	static inline var pillGapX:Float = 6.0;
	static inline var pillPadX:Float = 6.0;
	static inline var pillLabel:String = "…";

	var ranges:Array<TextFoldRange> = [];
	var hasHiddenInMap:Bool = false;
	var pillLayout:Null<TextLayout> = null;
	var pillMetrics:Null<TextMetrics> = null;
	var pillStyle:Null<TextStyle> = null;
	var pillColor:Null<Color> = null;

	/** Creates an empty folding controller. */
	internal function new() {}

	/** Whether no ranges are currently collapsed. */
	internal inline function isEmpty():Bool
		return ranges.length == 0;

	/** Returns a defensive copy of the active normalized fold ranges. */
	internal function activeRanges():Array<TextFoldRange>
		return ranges.copy();

	/**
	 * Normalizes fold ranges into a strictly sorted, disjoint list within `0...maxLine + 1`.
	 * Subsumed inner folds are dropped and overlapping folds are merged.
	 */
	internal static function normalize(input:Null<Array<TextFoldRange>>, maxLine:Int):Array<TextFoldRange> {
		if (input == null || input.length == 0 || maxLine <= 0)
			return [];
		final filtered:Array<TextFoldRange> = [];
		for (r in input) {
			if (r.startLine < 0 || r.startLine >= maxLine)
				continue;
			final end = r.endLine > maxLine ? maxLine : r.endLine;
			if (end <= r.startLine)
				continue;
			filtered.push(TextFoldRange(r.startLine, end));
		}
		if (filtered.length <= 1)
			return filtered;
		filtered.sort((a, b) -> {
			if (a.startLine != b.startLine)
				return a.startLine - b.startLine;
			return b.endLine - a.endLine;
		});
		final merged:Array<TextFoldRange> = [];
		for (r in filtered) {
			if (merged.length == 0) {
				merged.push(r);
				continue;
			}
			final prev = merged[merged.length - 1];
			if (r.startLine <= prev.endLine) {
				if (r.endLine > prev.endLine)
					merged[merged.length - 1] = TextFoldRange(prev.startLine, r.endLine);
			} else {
				merged.push(r);
			}
		}
		return merged;
	}

	/** Replaces active fold ranges (normalizing against `owner.paragraphCount - 1`) and syncs `owner.map`. */
	internal function setRanges(owner:TextEditorLayout, next:Null<Array<TextFoldRange>>):Bool {
		final normalized = normalize(next, owner.paragraphCount - 1);
		if (sameRanges(ranges, normalized) && hasHiddenInMap == (normalized.length > 0))
			return false;
		ranges = normalized;
		return syncMap(owner);
	}

	/** Re-clamps active fold ranges after a document edit and syncs hidden flags on `owner.map`. */
	internal function reclampAndSync(owner:TextEditorLayout):Bool {
		if (ranges.length == 0 && !hasHiddenInMap)
			return false;
		ranges = normalize(ranges, owner.paragraphCount - 1);
		return syncMap(owner);
	}

	/** Removes a single folded range (matching `startLine` and overlapping range). Returns whether it existed. */
	internal function unfoldRange(owner:TextEditorLayout, target:TextFoldRange):Bool {
		if (ranges.length == 0)
			return false;
		final next:Array<TextFoldRange> = [];
		var removed = false;
		for (r in ranges) {
			if (r.startLine == target.startLine || (r.startLine <= target.endLine && target.startLine <= r.endLine))
				removed = true;
			else
				next.push(r);
		}
		if (!removed)
			return false;
		ranges = next;
		syncMap(owner);
		return true;
	}

	/** Returns true when logical line `line` is hidden inside any collapsed fold (`startLine < line <= endLine`). */
	internal function isLineHidden(line:Int):Bool {
		var low = 0;
		var high = ranges.length - 1;
		while (low <= high) {
			final mid = (low + high) >> 1;
			final r = ranges[mid];
			if (line <= r.startLine)
				high = mid - 1;
			else if (line > r.endLine)
				low = mid + 1;
			else
				return true;
		}
		return false;
	}

	/** Returns the collapsed fold starting at logical line `line`, or null. */
	internal function foldStartingAt(line:Int):Null<TextFoldRange> {
		var low = 0;
		var high = ranges.length - 1;
		while (low <= high) {
			final mid = (low + high) >> 1;
			final r = ranges[mid];
			if (line < r.startLine)
				high = mid - 1;
			else if (line > r.startLine)
				low = mid + 1;
			else
				return r;
		}
		return null;
	}

	/** Returns the collapsed fold hiding logical line `line` (`startLine < line <= endLine`), or null. */
	internal function foldContaining(line:Int):Null<TextFoldRange> {
		var low = 0;
		var high = ranges.length - 1;
		while (low <= high) {
			final mid = (low + high) >> 1;
			final r = ranges[mid];
			if (line <= r.startLine)
				high = mid - 1;
			else if (line > r.endLine)
				low = mid + 1;
			else
				return r;
		}
		return null;
	}

	/** Returns the next visible logical line index in `direction` (`-1` or `1`), skipping hidden blocks. */
	internal function nextVisibleLine(line:Int, direction:Int, lineCount:Int):Int {
		if (lineCount <= 0)
			return 0;
		var target = line.clamp(0, lineCount - 1);
		if (direction == 0 || ranges.length == 0)
			return (target + (direction > 0 ? 1 : direction < 0 ? -1 : 0)).clamp(0, lineCount - 1);
		if (direction > 0) {
			final startFold = foldStartingAt(target);
			if (startFold != null)
				return (startFold.endLine + 1).clamp(0, lineCount - 1);
			final inside = foldContaining(target);
			if (inside != null)
				return (inside.endLine + 1).clamp(0, lineCount - 1);
			final next = target + 1;
			if (next >= lineCount)
				return lineCount - 1;
			final nextFold = foldContaining(next);
			return nextFold != null ? (nextFold.endLine + 1).clamp(0, lineCount - 1) : next;
		}
		final inside = foldContaining(target);
		if (inside != null)
			return inside.startLine;
		final prev = target - 1;
		if (prev <= 0)
			return 0;
		final prevFold = foldContaining(prev);
		return prevFold != null ? prevFold.startLine : prev;
	}

	/** Synchronizes `LayoutSegment.hidden` flags on `owner.map`, splitting gaps along fold boundaries when needed. */
	internal function syncMap(owner:TextEditorLayout):Bool {
		if (ranges.length == 0 && !hasHiddenInMap)
			return false;
		if (ranges.length > 0)
			splitGapsAtFoldBoundaries(owner);
		var changed = false;
		var line = 0;
		var prevLineHidden = false;
		final total = owner.map.length;
		var index = 0;
		while (index < total) {
			final batchEnd = (index + 64).min(total);
			final items = owner.map.slice(index, batchEnd);
			for (offset in 0...items.length) {
				final seg = items[offset];
				final nextHidden = seg.lines == 0 ? prevLineHidden : (ranges.length > 0 && isLineHidden(line));
				if (seg.hidden != nextHidden) {
					seg.hidden = nextHidden;
					owner.map.refresh(index + offset);
					changed = true;
				}
				if (seg.lines > 0) {
					prevLineHidden = nextHidden;
					line += seg.lines;
				}
			}
			index = batchEnd;
		}
		hasHiddenInMap = ranges.length > 0;
		if (changed) {
			owner.clearRangeGeometryCache();
			owner.geometryRevision++;
			owner.visualRowsRevision++;
			owner.coveredTop = 1.0;
			owner.coveredBottom = 0.0;
		}
		return changed;
	}

	function splitGapsAtFoldBoundaries(owner:TextEditorLayout):Void {
		for (r in ranges) {
			splitGapIfInside(owner, r.startLine + 1);
			splitGapIfInside(owner, r.endLine + 1);
		}
	}

	function splitGapIfInside(owner:TextEditorLayout, splitLine:Int):Void {
		if (splitLine <= 0 || splitLine >= owner.paragraphCount)
			return;
		final cursor = owner.map.seekLine(splitLine);
		final seg = cursor.item;
		if (seg == null || !seg.gap)
			return;
		final gapStartLine = cursor.start.lines;
		final localSplit = splitLine - gapStartLine;
		if (localSplit <= 0 || localSplit >= seg.lines)
			return;
		final splitStartOffset = owner.offsets.paragraphRangeAtIndex(splitLine).start;
		final beforeLines = localSplit;
		final beforeChars = splitStartOffset - cursor.start.span - beforeLines;
		final afterLines = seg.lines - localSplit;
		final itemEnd = cursor.start.span + seg.characters + seg.lines;
		final afterChars = itemEnd - splitStartOffset - afterLines;
		final beforeGap = owner.oracle.gap(beforeLines, beforeChars);
		final afterGap = owner.oracle.gap(afterLines, afterChars);
		beforeGap.hidden = seg.hidden;
		afterGap.hidden = seg.hidden;
		owner.map.replace(cursor.index, cursor.index + 1, [beforeGap, afterGap]);
	}

	/** Returns the fold range whose inline `…` pill intersects `(x, y)` in document layout coordinates, or null. */
	internal function pillAt(owner:TextEditorLayout, x:Float, y:Float):Null<TextFoldRange> {
		if (ranges.length == 0 || !x.isFinite() || !y.isFinite() || x < 0.0 || y < 0.0)
			return null;
		if (owner.map.length == 0 || y >= owner.map.summary().height)
			return null;
		final vis = owner.segmentAtY(y);
		if (vis.segment.breaks == 0 || vis.segment.hidden)
			return null;
		final fold = foldStartingAt(vis.line);
		if (fold == null)
			return null;
		final pillW = ensurePillMetrics(owner).width + pillPadX * 2.0;
		final rect = pillRect(owner, vis, pillW);
		if (x >= rect.x && x <= rect.x + rect.width && y >= rect.y && y <= rect.y + rect.height)
			return fold;
		return null;
	}

	/** Paints subtle inline `…` pills at the end of visible folded header lines. */
	internal function paintPills(owner:TextEditorLayout, canvas:Canvas, color:Color,
			visibleList:Array<VisibleSegment>, minX:Float, maxX:Float):Void {
		if (ranges.length == 0 || visibleList.length == 0)
			return;
		final fg = Color.rgba(color.red, color.green, color.blue, color.alpha * 0.85);
		final bg = Color.rgba(color.red, color.green, color.blue, color.alpha * 0.14);
		final border = Color.rgba(color.red, color.green, color.blue, color.alpha * 0.26);
		var cached:Null<TextLayout> = null;
		var pillW = 0.0;
		var metricsH = 0.0;
		for (vis in visibleList) {
			if (vis.segment.breaks == 0 || vis.segment.hidden)
				continue;
			if (foldStartingAt(vis.line) == null)
				continue;
			if (cached == null) {
				final ensured = ensurePillLayout(owner, fg);
				cached = ensured.layout;
				pillW = ensured.metrics.width + pillPadX * 2.0;
				metricsH = ensured.metrics.height;
			}
			final rect = pillRect(owner, vis, pillW);
			if (rect.x > maxX || rect.x + rect.width < minX)
				continue;
			canvas.fillRoundedRect(rect, 3.5, border);
			if (rect.width > 2.0 && rect.height > 2.0)
				canvas.fillRoundedRect(Rect(rect.x + 1.0, rect.y + 1.0, rect.width - 2.0, rect.height - 2.0),
					2.5, bg);
			final textY = rect.y + (rect.height - metricsH) * 0.5;
			canvas.drawText(cached, rect.x + pillPadX, textY);
		}
	}

	function pillRect(owner:TextEditorLayout, vis:VisibleSegment, pillW:Float):Rect {
		final proj = vis.segment.inlayProjection;
		final textEnd = vis.segment.endsWithCr && vis.segment.characters > 0
			? vis.segment.characters - 1 : vis.segment.characters;
		final eolVis = proj != null ? proj.docToVisual(textEnd, true) : textEnd;
		final eolCaret = TextEditorLayout.segmentCaretAt(vis.layout, eolVis, 0);
		final lineTop = vis.top + eolCaret.y + eolCaret.ascender.min(eolCaret.descender);
		final lineH = (eolCaret.descender - eolCaret.ascender).abs().max(owner.textStyle.fontSize);
		final pillH = (lineH - 4.0).max(12.0).min(lineH);
		final pillTop = lineTop + (lineH - pillH) * 0.5;
		return Rect(eolCaret.x + pillGapX, pillTop, pillW, pillH);
	}

	function ensurePillMetrics(owner:TextEditorLayout):TextMetrics {
		final fg = pillColor ?? Color.rgba(0.8, 0.8, 0.8, 0.85);
		return ensurePillLayout(owner, fg).metrics;
	}

	function ensurePillLayout(owner:TextEditorLayout, fg:Color):{layout:TextLayout, metrics:TextMetrics} {
		final style = owner.textStyle.withFontSize((owner.textStyle.fontSize * 0.86).max(10.0));
		var current = pillLayout;
		var metrics = pillMetrics;
		if (current == null || metrics == null || pillStyle == null || pillStyle != style) {
			if (current != null) {
				current.dispose();
				TextEditorLayout.liveLayouts--;
			}
			if (TextEditorLayout.liveLayouts >= TextEditorLayout.globalLayoutBudget)
				owner.releaseIdleLayouts();
			current = TextLayout.create(owner.fonts, pillLabel, 1.0e30, style, ParagraphStyle(TextWrap.None));
			TextEditorLayout.liveLayouts++;
			current.setColor(fg);
			metrics = current.measure();
			pillLayout = current;
			pillMetrics = metrics;
			pillStyle = style;
			pillColor = fg;
		} else if (pillColor == null || !std.Equality.equals(pillColor, fg)) {
			current.setColor(fg);
			pillColor = fg;
		}
		return {layout: current, metrics: metrics};
	}

	static function sameRanges(a:Array<TextFoldRange>, b:Array<TextFoldRange>):Bool {
		if (a.length != b.length)
			return false;
		for (i in 0...a.length)
			if (a[i] != b[i])
				return false;
		return true;
	}

	/** Releases the cached `…` pill native layout and clears active fold state. */
	public function dispose():Void {
		final current = pillLayout;
		if (current != null) {
			current.dispose();
			TextEditorLayout.liveLayouts--;
			pillLayout = null;
		}
		pillMetrics = null;
		pillStyle = null;
		pillColor = null;
		ranges.truncate(0);
		hasHiddenInMap = false;
	}
}

package haxeon.ui.widgets.text;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextMetrics;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.TextShapingRun;
import haxeon.ui.widgets.text.SegmentMap.SegmentInlayEntry;
import haxeon.ui.widgets.text.SegmentMap.SegmentInlayProjection;
import haxeon.ui.widgets.text.TextDecoration.TextInlineHint;
import haxeon.ui.widgets.text.TextEditorLayout.VisibleSegment;

/**
 * Manages the bounded inline-hint layout cache and `U+FFFC` mid-line inlay projections
 * for a single `TextEditorLayout`.
 */
internal class TextEditorInlays implements Disposable {
	static inline final maxCachedLayouts:Int = 128;
	static inline final pillPadX:Float = 4.0;

	final scratch:Array<TextInlineHint> = [];
	final layouts:Map<InlineHintKey, InlineHintCached> = [];
	var count:Int = 0;
	var cachedStyle:Null<TextStyle> = null;

	/** Creates an empty inline-hint cache with reusable scratch storage. */
	internal function new() {}

	/** Whether this cache currently holds any live native `TextLayout` instances. */
	internal function hasCachedLayouts():Bool
		return count > 0;

	/** Disposes all cached hint layouts, updating `TextEditorLayout.liveLayouts`. */
	internal function clear():Void {
		for (entry in layouts) {
			entry.layout.dispose();
			TextEditorLayout.liveLayouts--;
		}
		layouts.clear();
		count = 0;
		cachedStyle = null;
	}

	/** Releases all cached layouts and truncates the scratch buffer. */
	public function dispose():Void {
		clear();
		scratch.truncate(0);
	}

	/** Looks up or creates a cached native `TextLayout` for one inline hint label and color. */
	internal function layoutFor(owner:TextEditorLayout, text:String, color:Color):InlineHintCached {
		final hintStyle = owner.textStyle.withFontSize((owner.textStyle.fontSize * 0.85).max(10.0));
		if (cachedStyle == null || cachedStyle != hintStyle) {
			clear();
			cachedStyle = hintStyle;
		}
		final key = InlineHintKey(text, color.toRgbaInt());
		var cached = layouts.get(key);
		if (cached != null)
			return cached;
		if (count >= maxCachedLayouts) {
			clear();
			cachedStyle = hintStyle;
		}
		if (TextEditorLayout.liveLayouts >= TextEditorLayout.globalLayoutBudget)
			owner.releaseIdleLayouts();
		final hintPara = ParagraphStyle(TextWrap.None);
		final created = TextLayout.create(owner.fonts, text, 1.0e30, hintStyle, hintPara);
		TextEditorLayout.liveLayouts++;
		created.setColor(color);
		final entry = InlineHintCached(created, created.measure());
		layouts.set(key, entry);
		count++;
		return entry;
	}

	/** Restores a segment from an inlay projection back to its plain raw text layout. */
	internal function restorePlainSegment(owner:TextEditorLayout, vis:VisibleSegment):Bool {
		final seg = vis.segment;
		final proj = seg.inlayProjection;
		if (proj == null)
			return false;
		final oldHeight = seg.height;
		seg.inlayProjection = null;
		vis.layout.update(proj.rawText, owner.width, owner.textStyle, owner.styleFor(seg));
		seg.renderColor = null;
		seg.renderRanges = null;
		seg.hasRenderPackedRanges = false;
		seg.rowsCache = null;
		seg.hasFirstCaretY = false;
		owner.measureSegment(seg, vis.layout);
		owner.map.refresh(vis.index);
		owner.clearRangeGeometryCache();
		owner.bumpGeometryRevision();
		return (seg.height - oldHeight).abs() > 0.01;
	}

	/** Rebuilds a segment's layout with `U+FFFC` inline objects reserving pill space for each hint. */
	internal function applySegmentInlays(owner:TextEditorLayout, vis:VisibleSegment,
			hints:Array<TextInlineHint>, startIdx:Int, count:Int, textEnd:Int,
			hintStyle:TextStyle):Bool {
		final seg = vis.segment;
		final rawText = TextEditorLayout.rawSegmentText(seg, vis.layout);
		final oldHeight = seg.height;
		final entries:Array<SegmentInlayEntry> = [];
		final parts:Array<String> = [];
		final runs:Array<TextShapingRun> = [];
		var prevDoc = 0;
		var visCursor = 0;
		for (i in 0...count) {
			final hint = hints[startIdx + i];
			final localDoc = (hint.offset - vis.start).clamp(0, textEnd);
			if (localDoc > prevDoc) {
				parts.push(owner.offsets.sliceCodepoints(vis.start + prevDoc, vis.start + localDoc));
				final nextVis = visCursor + (localDoc - prevDoc);
				runs.push(TextShapingRun(visCursor, nextVis, owner.textStyle));
				visCursor = nextVis;
				prevDoc = localDoc;
			}
			final cached = layoutFor(owner, hint.text, hint.color);
			final marginLeft = hint.paddingLeft ? 3.0 : 1.0;
			final marginRight = hint.paddingRight ? 3.0 : 1.0;
			final pillWidth = cached.metrics.width + pillPadX * 2.0;
			final objectWidth = marginLeft + pillWidth + marginRight;
			// Keep objectHeight <= 1px so NativeKit's object_metrics never inflates line ascent/descent.
			final objectHeight = 1.0;
			final visualIndex = visCursor;
			parts.push("\uFFFC");
			runs.push(TextShapingRun(visualIndex, visualIndex + 1, owner.textStyle, objectWidth, objectHeight));
			entries.push(SegmentInlayEntry(localDoc, visualIndex, hint, pillWidth, marginLeft,
				marginRight, objectWidth, objectHeight));
			visCursor++;
		}
		if (prevDoc < seg.characters) {
			parts.push(owner.offsets.sliceCodepoints(vis.start + prevDoc, vis.start + seg.characters));
			final endVis = visCursor + (seg.characters - prevDoc);
			runs.push(TextShapingRun(visCursor, endVis, owner.textStyle));
			visCursor = endVis;
		}
		final projectedText = parts.join("");
		seg.inlayProjection = SegmentInlayProjection(rawText, seg.characters, projectedText, entries, hintStyle);
		vis.layout.updateRuns(projectedText, owner.width, runs, owner.styleFor(seg));
		seg.renderColor = null;
		seg.renderRanges = null;
		seg.hasRenderPackedRanges = false;
		seg.rowsCache = null;
		seg.hasFirstCaretY = false;
		owner.measureSegment(seg, vis.layout);
		owner.map.refresh(vis.index);
		owner.clearRangeGeometryCache();
		owner.bumpGeometryRevision();
		return (seg.height - oldHeight).abs() > 0.01;
	}

	/** Synchronizes mid-line inlay projections on visible segments before painting text and decorations. */
	internal function syncForVisible(owner:TextEditorLayout, visibleList:Array<VisibleSegment>):Bool {
		if (visibleList.length == 0)
			return false;
		final provider = owner.inlineHintProvider;
		var heightChanged = false;
		if (provider == null) {
			for (vis in visibleList) {
				if (restorePlainSegment(owner, vis))
					heightChanged = true;
			}
			return heightChanged;
		}
		final hintStyle = owner.textStyle.withFontSize((owner.textStyle.fontSize * 0.85).max(10.0));
		final docLen = owner.offsets.codepointCount;
		for (group in owner.groups(visibleList)) {
			final groupStart = group[0].start;
			final lastItem = group[group.length - 1];
			var groupLimit = lastItem.end + lastItem.segment.breaks;
			if (groupLimit > docLen)
				groupLimit = docLen;
			final hints = provider(groupStart, groupLimit);
			scratch.truncate(0);
			if (hints != null && hints.length > 0) {
				var sorted = true;
				var prevOffset = -1;
				for (hint in hints) {
					if (hint.text.isEmpty())
						continue;
					if (hint.offset < prevOffset)
						sorted = false;
					prevOffset = hint.offset;
					scratch.push(hint);
				}
				if (!sorted && scratch.length > 1)
					scratch.sort((a, b) -> std.Comparison.compare(a.offset, b.offset));
			}
			final hintCount = scratch.length;
			var hi = 0;
			for (vis in group) {
				final seg = vis.segment;
				final segLimit = vis.end + seg.breaks;
				final includeLimit = segLimit == docLen;
				while (hi < hintCount && scratch[hi].offset < vis.start)
					hi++;
				final segStartIdx = hi;
				while (hi < hintCount) {
					final off = scratch[hi].offset;
					if (off > segLimit || (off == segLimit && !includeLimit))
						break;
					hi++;
				}
				final count = hi - segStartIdx;
				if (count == 0) {
					if (restorePlainSegment(owner, vis))
						heightChanged = true;
				} else {
					final textEnd = seg.endsWithCr && seg.characters > 0 ? seg.characters - 1 : seg.characters;
					final proj = seg.inlayProjection;
					if (proj == null || !proj.matches(scratch, segStartIdx, count, vis.start, textEnd, hintStyle)) {
						if (applySegmentInlays(owner, vis, scratch, segStartIdx, count, textEnd, hintStyle))
							heightChanged = true;
					}
				}
			}
			scratch.truncate(0);
		}
		return heightChanged;
	}

	/** Returns the inline hint pill intersecting `(x, y)` in document layout coordinates, or null. */
	internal function inlineHintAt(owner:TextEditorLayout, x:Float, y:Float):Null<TextInlineHint> {
		if (!x.isFinite() || !y.isFinite() || x < 0.0 || y < 0.0)
			return null;
		if (owner.map.length == 0 || y >= owner.map.summary().height)
			return null;
		final vis = owner.segmentAtY(y);
		final proj = vis.segment.inlayProjection;
		if (proj == null)
			return null;
		final fontSize = owner.textStyle.fontSize;
		for (entry in proj.entries) {
			final caret = TextEditorLayout.segmentCaretAt(vis.layout, entry.visualIndex, 0);
			final pillX = caret.x + entry.marginLeft;
			if (x < pillX || x > pillX + entry.pillWidth)
				continue;
			final lineTop = vis.top + caret.y + caret.ascender.min(caret.descender);
			final lineHeight = (caret.descender - caret.ascender).abs().max(fontSize);
			final pillHeight = (lineHeight - 2.0).max(12.0);
			final pillTop = lineTop + (lineHeight - pillHeight) * 0.5;
			if (y >= pillTop && y <= pillTop + pillHeight)
				return entry.hint;
		}
		return null;
	}

	/** Paints cached inline hint pills directly inside the gaps shaped for each `U+FFFC` inline object. */
	internal function paintPills(owner:TextEditorLayout, canvas:Canvas,
			visibleList:Array<VisibleSegment>, minX:Float, maxX:Float):Void {
		for (vis in visibleList) {
			final proj = vis.segment.inlayProjection;
			if (proj == null)
				continue;
			for (entry in proj.entries) {
				final caret = TextEditorLayout.segmentCaretAt(vis.layout, entry.visualIndex, 0);
				final pillX = caret.x + entry.marginLeft;
				if (pillX > maxX || pillX + entry.pillWidth < minX)
					continue;
				final lineTop = vis.top + caret.y + caret.ascender.min(caret.descender);
				final lineHeight = (caret.descender - caret.ascender).abs().max(owner.textStyle.fontSize);
				final pillHeight = (lineHeight - 2.0).max(12.0);
				final pillTop = lineTop + (lineHeight - pillHeight) * 0.5;
				final cached = layoutFor(owner, entry.hint.text, entry.hint.color);
				if (entry.hint.background.alpha > 0.0) {
					canvas.fillRoundedRect(Rect(pillX, pillTop, entry.pillWidth, pillHeight), 3.5,
						entry.hint.background);
				}
				final textY = pillTop + (pillHeight - cached.metrics.height) * 0.5;
				canvas.drawText(cached.layout, pillX + pillPadX, textY);
			}
		}
	}
}

/** Cache key pairing inline hint text with packed RGBA color. */
private struct InlineHintKey implements Hashable {
	public final text:String;
	public final rgba:Int;
}

/** Cached native `TextLayout` and measured metrics for an inline hint pill. */
private class InlineHintCached {
	public function new(public final layout:TextLayout, public final metrics:TextMetrics) {}
}

package haxeon.ui.widgets.text;

import haxeon.ui.Canvas;
import haxeon.ui.Canvas.LineCap;
import haxeon.ui.Canvas.LineJoin;
import haxeon.ui.Color;
import haxeon.ui.Paint;
import haxeon.ui.Paint.SolidPaint;
import haxeon.ui.Path;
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
			throw "Text decoration arguments are invalid";
		if (start == end && kind != WholeLineBackground)
			throw "Only a whole-line decoration may have an empty range";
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
				rects.push(new Rect(0.0, top, layout.width, height.max(1.0)));
		} else if (kind == WholeLineBackground) {
			for (rect in layout.wholeLineRects(start, end, minY, maxY))
				rects.push(rect);
		} else {
			var underline = kind == Underline || kind == WavyUnderline ? layout.underlineRects(start, end, minY, maxY) : null;
			if (underline != null)
				return underline;
			for (rect in layout.selectionRangeRects(new TextPosition(start, 0),
				new TextPosition(end, 0), minY, maxY))
				rects.push(new Rect(rect.x, rect.y, rect.width, rect.height));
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
				&& (previous.height - rect.height).abs() < 0.01 && rect.x <= previous.x + previous.width + 0.01)
				merged[merged.length - 1] = new Rect(previous.x, previous.y,
					(previous.x + previous.width).max(rect.x + rect.width) - previous.x,
					previous.height);
			else
				merged.push(rect);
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
					canvas.fillRectIfPositive(new Rect(left, rect.y, right - left, rect.height), color);
				case Underline:
					canvas.fillRectIfPositive(new Rect(left, rect.y + rect.height - 1.0,
						right - left, 1.0), color);
				case WavyUnderline:
					var baseline = rect.y + rect.height - 2.0;
					// Only a whole underline is kept: a clipped one changes width as the view scrolls sideways, and each
					// width would stay in the cache.
					var whole = left == rect.x && right == rect.x + rect.width;
					var wave = whole ? WavyUnderlines.wave(right - left, canvas) : null;
					var paint = wave == null ? null : WavyUnderlines.paint(color, canvas);
					if (wave != null && paint != null) {
						// The same wave, moved into place: the renderer tessellates a path once and caches it by its
						// handle, so a wave that only moves (text typed before it, scrolling) is not tessellated again.
						canvas.save();
						canvas.translate(left, baseline);
						// Butt caps and miter joins: the wave's segments meet tangent, so a round join only added a fan of
						// vertices at every flattened point (about 1500 vertices per underline, uploaded every frame).
						canvas.stroke(wave, paint, 1.0, LineCap.Butt, LineJoin.Miter);
						canvas.restore();
					} else {
						canvas.save();
						canvas.translate(left, baseline);
						canvas.strokeTransient(WavyUnderlines.build(new PathBuilder(), right - left).build(), color, 1.0,
							LineCap.Butt, LineJoin.Miter);
						canvas.restore();
					}
			}
		}
	}
}

/**
	Wavy underline paths by width (to a quarter pixel), starting at (0, 0), and their paints by color: a diagnostic's
	underline is the same path every frame. Stroking a new path each frame tessellated every visible underline again per
	frame (41 underlines: about 5 ms and 3.6 MB of vertex uploads per typed key in Exosuit).
	Bounded by LRU eviction: when full, the least-recently-used native resource is evicted and disposed after the
	current canvas update (so any command already recorded in this frame or a retained display list keeps its native
	reference). `dispose()` releases every cached native resource on context teardown.
**/
internal class WavyUnderlines {
	static inline final MAX_WAVES = 512;
	static inline final MAX_PAINTS = 64;
	static final waves:Map<Int, WaveCacheEntry> = [];
	static var waveHead:Null<WaveCacheEntry> = null;
	static var waveTail:Null<WaveCacheEntry> = null;
	static var waveCount = 0;
	static final paints:Map<Color, WavePaintEntry> = [];
	static var paintHead:Null<WavePaintEntry> = null;
	static var paintTail:Null<WavePaintEntry> = null;
	static var paintCount = 0;

	/** Segments of 3 px, alternately above and below the baseline, from x = 0 to `width`. */
	public static function build(path:PathBuilder, width:Float):PathBuilder {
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

	public static function wave(width:Float, ?canvas:Canvas):Null<Path> {
		var key = Math.round(width * 4.0);
		if (key <= 0) return null;
		var cached = waves.get(key);
		if (cached != null) {
			touchWave(cached);
			return cached.path;
		}
		var created = build(new PathBuilder(), key / 4.0).build();
		if (waveCount >= MAX_WAVES) evictWave(canvas);
		var entry = new WaveCacheEntry(key, created);
		entry.next = waveHead;
		if (waveHead != null) waveHead.prev = entry;
		else waveTail = entry;
		waveHead = entry;
		waves.set(key, entry);
		waveCount++;
		return created;
	}

	public static function paint(color:Color, ?canvas:Canvas):Null<Paint> {
		var cached = paints.get(color);
		if (cached != null) {
			touchPaint(cached);
			return cached.paint;
		}
		var created:Paint = SolidPaint.create(color);
		if (paintCount >= MAX_PAINTS) evictPaint(canvas);
		var entry = new WavePaintEntry(color, created);
		entry.next = paintHead;
		if (paintHead != null) paintHead.prev = entry;
		else paintTail = entry;
		paintHead = entry;
		paints.set(color, entry);
		paintCount++;
		return created;
	}

	/** Releases every cached wavy underline path and paint. */
	public static function dispose():Void {
		var wave = waveHead;
		waveHead = null;
		waveTail = null;
		waves.clear();
		waveCount = 0;
		while (wave != null) {
			var next = wave.next;
			wave.prev = null;
			wave.next = null;
			wave.path.dispose();
			wave = next;
		}
		var paint = paintHead;
		paintHead = null;
		paintTail = null;
		paints.clear();
		paintCount = 0;
		while (paint != null) {
			var next = paint.next;
			paint.prev = null;
			paint.next = null;
			paint.paint.dispose();
			paint = next;
		}
	}

	static function touchWave(entry:WaveCacheEntry):Void {
		if (waveHead == entry) return;
		var prev = entry.prev;
		var next = entry.next;
		if (prev != null) prev.next = next;
		if (next != null) next.prev = prev;
		if (waveTail == entry) waveTail = prev;
		entry.prev = null;
		entry.next = waveHead;
		if (waveHead != null) waveHead.prev = entry;
		waveHead = entry;
		if (waveTail == null) waveTail = entry;
	}

	static function evictWave(canvas:Null<Canvas>):Void {
		var victim = waveTail;
		if (victim == null) return;
		var prev = victim.prev;
		waveTail = prev;
		if (prev != null) prev.next = null;
		else waveHead = null;
		victim.prev = null;
		victim.next = null;
		waves.remove(victim.key);
		waveCount--;
		if (canvas != null) canvas.deferDispose(victim.path);
		else victim.path.dispose();
	}

	static function touchPaint(entry:WavePaintEntry):Void {
		if (paintHead == entry) return;
		var prev = entry.prev;
		var next = entry.next;
		if (prev != null) prev.next = next;
		if (next != null) next.prev = prev;
		if (paintTail == entry) paintTail = prev;
		entry.prev = null;
		entry.next = paintHead;
		if (paintHead != null) paintHead.prev = entry;
		paintHead = entry;
		if (paintTail == null) paintTail = entry;
	}

	static function evictPaint(canvas:Null<Canvas>):Void {
		var victim = paintTail;
		if (victim == null) return;
		var prev = victim.prev;
		paintTail = prev;
		if (prev != null) prev.next = null;
		else paintHead = null;
		victim.prev = null;
		victim.next = null;
		paints.remove(victim.key);
		paintCount--;
		if (canvas != null) canvas.deferDispose(victim.paint);
		else victim.paint.dispose();
	}
}

private class WaveCacheEntry {
	public final key:Int;
	public final path:Path;
	public var prev:Null<WaveCacheEntry> = null;
	public var next:Null<WaveCacheEntry> = null;

	public function new(key:Int, path:Path) {
		this.key = key;
		this.path = path;
	}
}

private class WavePaintEntry {
	public final key:Color;
	public final paint:Paint;
	public var prev:Null<WavePaintEntry> = null;
	public var next:Null<WavePaintEntry> = null;

	public function new(key:Color, paint:Paint) {
		this.key = key;
		this.paint = paint;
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

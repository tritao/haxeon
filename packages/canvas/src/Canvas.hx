package haxeon.canvas;

import haxeon.canvas.Paint.GradientStop;
import haxeon.canvas.Paint.LinearGradientPaint;
import haxeon.canvas.Path.PathBuilder;

import haxeon.canvas.Paint.SolidPaint;

import nativekit.ffi.NativeKitCanvas;

/** Stateful, typed immediate-mode graphics encoder. */
class Canvas {
	final commands:CanvasCommandBuffer;
	// Native path creation copies elements; this scratch builder never escapes the canvas.
	final rectanglePathBuilder = PathBuilder();
	var state:CanvasState;
	var saved:Array<CanvasState>;
	var savedDepth:Int;
	var openLayers:Int;
	final transientResources:Array<CanvasResource>;
	/** When set, solid rectangles keep their path and paint between updates, so repainting identical content records
		identical commands and the retained list does not look changed. Each reset disposes the rectangles the previous
		update did not draw, so a paint of any size keeps its own and no more. Release with `releaseRetained`. */
	public var retainRectangles = false;
	// Rectangles drawn by the current update, and those kept from the previous one that it has not drawn yet.
	var paintedRects:Null<Map<PaintedRect, RetainedRectEntry>>;
	var retainedRects:Null<Map<PaintedRect, RetainedRectEntry>>;
	var paintedRectCount = 0;
	var retainedRectCount = 0;
	var wavyCache:Null<WavyUnderlineCache> = null;

	/** An empty canvas whose command buffer starts at `capacity` bytes. */
	public function new(capacity:Int = 4096) {
		commands = CanvasCommandBuffer(capacity);
		state = CanvasState();
		saved = [];
		savedDepth = 0;
		openLayers = 0;
		transientResources = [];
	}

	/** Clears the recorded commands and the state, for the next paint. */
	public function reset():Void {
		releaseTransientResources();
		sweepRetained();
		commands.reset();
		state.reset();
		savedDepth = 0;
		openLayers = 0;
	}

	/** Saves transform, alpha, paint, composite, and clip state. */
	public function save():Void {
		if (savedDepth == saved.length)
			saved.push(CanvasState());
		saved[savedDepth].copyFrom(state);
		savedDepth++;
		commands.save();
	}

	/** Restores the most recently saved state. */
	public function restore():Void {
		if (savedDepth == 0)
			throw Exception("Canvas restore without a matching save");
		commands.restore();
		savedDepth--;
		state.copyFrom(saved[savedDepth]);
	}

	/** Runs `action`, then restores the transform, clip, alpha and composite mode it began with. */
	public function withState(action:(Canvas) -> Void):Void {
		save();
		defer restore();
		action(this);
	}

	/** Replaces the transform. */
	public function setTransform(transform:Transform2D):Void {
		setTransformValues(transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty);
	}

	/** Sets the identity transform. */
	public function resetTransform():Void
		setTransformValues(1.0, 0.0, 0.0, 1.0, 0.0, 0.0);

	/** Moves later drawing by (`x`, `y`), in the current transform's space. */
	public function translate(x:Float, y:Float):Void {
		setTransformValues(state.a, state.b, state.c, state.d,
			state.a * x + state.c * y + state.tx,
			state.b * x + state.d * y + state.ty);
	}

	/** Scales later drawing by `x` and `y`. */
	public function scale(x:Float, y:Float):Void
		setTransformValues(state.a * x, state.b * x, state.c * y, state.d * y,
			state.tx, state.ty);

	/** Rotates later drawing by `radians`, clockwise. */
	public function rotate(radians:Float):Void {
		var cosine = radians.cos();
		var sine = radians.sin();
		setTransformValues(state.a * cosine + state.c * sine,
			state.b * cosine + state.d * sine,
			-state.a * sine + state.c * cosine,
			-state.b * sine + state.d * cosine,
			state.tx, state.ty);
	}

	/** Skews later drawing by `xRadians` and `yRadians`. */
	public function skew(xRadians:Float, yRadians:Float):Void {
		var x = xRadians.tan();
		var y = yRadians.tan();
		setTransformValues(state.a + state.c * y, state.b + state.d * y,
			state.a * x + state.c, state.b * x + state.d,
			state.tx, state.ty);
	}

	function setTransformValues(a:Float, b:Float, c:Float, d:Float, tx:Float, ty:Float):Void {
		state.a = a;
		state.b = b;
		state.c = c;
		state.d = d;
		state.tx = tx;
		state.ty = ty;
		commands.transform(a, b, c, d, tx, ty);
	}

	/** Multiplies later drawing's opacity by `alpha`. Throws outside 0..1. */
	public function setAlpha(alpha:Float):Void {
		if (alpha < 0.0 || alpha > 1.0)
			throw Exception("Canvas alpha must be in the range 0..1");
		commands.globalAlpha(alpha);
	}

	internal function setPaint(paint:Paint):Void {
		commands.paint(paint);
	}

	/** How later drawing combines with what is under it. */
	public function setComposite(mode:CompositeMode):Void {
		commands.composite(mode);
	}

	/** Clips later drawing to `rect`, until the state is restored. */
	public function clip(rect:Rect):Void {
		commands.clipRect(rect.x, rect.y, rect.width, rect.height);
	}

	/** Runs `action` clipped to `rect`, then restores the state. */
	public function withClip(rect:Rect, action:(Canvas) -> Void):Void
		withState(canvas -> {
			canvas.clip(rect);
			action(canvas);
		});

	/** Fills `path` with `paint`. */
	public function fill(path:Path, paint:Paint):Void {
		setPaint(paint);
		commands.drawPath(path);
	}

	/** Fills a transient path and transfers its lifetime to this canvas update. */
	public function fillTransient(path:Path, color:Color):Void {
		if (path == null || path.isDisposed())
			throw Exception("Transient fill requires a live path and color");
		try {
			var paint = SolidPaint.create(color);
			try {
				fill(path, paint);
				transientResources.push(path);
				transientResources.push(paint);
			} catch (error:Exception) {
				paint.dispose();
				throw error;
			}
		} catch (error:Exception) {
			path.dispose();
			throw error;
		}
	}

	/** Strokes `path` with `paint`, `width` wide. */
	public function stroke(path:Path, paint:Paint, width:Float, cap:LineCap = LineCap.Butt,
			join:LineJoin = LineJoin.Miter,
			miterLimit:Float = 4.0):Void {
		setPaint(paint);
		commands.strokePath(path, width, cap, join, miterLimit);
	}

	/** Strokes a transient path and transfers its lifetime to this canvas update. */
	public function strokeTransient(path:Path, color:Color, width:Float,
			cap:LineCap = LineCap.Round, join:LineJoin = LineJoin.Round,
			miterLimit:Float = 4.0):Void {
		if (path == null || path.isDisposed() || width <= 0.0)
			throw Exception("Transient stroke requires a live path, color, and positive width");
		try {
			var paint = SolidPaint.create(color);
			try {
				stroke(path, paint, width, cap, join, miterLimit);
				transientResources.push(path);
				transientResources.push(paint);
			} catch (error:Exception) {
				paint.dispose();
				throw error;
			}
		} catch (error:Exception) {
			path.dispose();
			throw error;
		}
	}

	/** Adds one filled rectangle using a transient path and solid paint resource. */
	public function fillRect(rect:Rect, color:Color):Void {
		if (rect.width <= 0.0 || rect.height <= 0.0)
			throw Exception("Filled rectangle requires positive bounds and a color");
		if (retainRectangles) {
			var painted = paintedRects;
			var retained = retainedRects;
			if (painted == null || retained == null) {
				painted = Map();
				retained = Map();
				paintedRects = painted;
				retainedRects = retained;
			}
			var key = PaintedRect(rect, color);
			var entry = painted.get(key);
			if (entry == null) {
				entry = retained.get(key);
				if (entry != null) {
					retained.remove(key);
					retainedRectCount--;
					painted.set(key, entry);
					paintedRectCount++;
				}
			}
			if (entry == null) {
				entry = createRetainedRectEntry(rect, color);
				painted.set(key, entry);
				paintedRectCount++;
			}
			fill(entry.path, entry.paint);
			return;
		}
		var path = rectanglePathBuilder.clear().moveTo(rect.x, rect.y).lineTo(rect.x + rect.width, rect.y)
			.lineTo(rect.x + rect.width, rect.y + rect.height).lineTo(rect.x, rect.y + rect.height)
			.close().build();
		try {
			var paint = SolidPaint.create(color);
			try {
				fill(path, paint);
				transientResources.push(path);
				transientResources.push(paint);
			} catch (error:Exception) {
				paint.dispose();
				throw error;
			}
		} catch (error:Exception) {
			path.dispose();
			throw error;
		}
	}

	/**
	 * Strokes a wavy underline of `width` at the current origin with `color`, built by `build`. When `retainRectangles`
	 * and `retain` are both true and `width` is finite and at most 4096 logical pixels, paths (quantized to a quarter
	 * pixel) and solid paints are kept in a bounded per-canvas LRU cache so moving or scrolling an underline reuses its
	 * tessellated path without sharing native handles across windows. Evicted resources stay alive in
	 * `transientResources` until the current update submits or resets.
	 */
	internal function strokeWavyUnderline(width:Float, color:Color, retain:Bool,
			build:(PathBuilder, Float) -> PathBuilder):Void {
		if (!width.isFinite() || width <= 0.0)
			return;
		if (retainRectangles && retain && width <= WavyUnderlineCache.MAX_WIDTH) {
			var key = Math.round(width * 4.0);
			if (key > 0) {
				var cache = wavyCache;
				if (cache == null) {
					cache = WavyUnderlineCache();
					wavyCache = cache;
				}
				var wave = cache.wave(key, build, rectanglePathBuilder, transientResources);
				var paint = cache.paint(color, transientResources);
				// Butt caps and miter joins: the wave's segments meet tangent, so round joins would add a vertex fan at
				// every flattened point.
				stroke(wave, paint, 1.0, LineCap.Butt, LineJoin.Miter);
				return;
			}
		}
		strokeTransient(build(rectanglePathBuilder.clear(), width).build(), color, 1.0, LineCap.Butt, LineJoin.Miter);
	}

	function createRetainedRectEntry(rect:Rect, color:Color):RetainedRectEntry {
		var retainedPath = rectanglePathBuilder.clear().moveTo(rect.x, rect.y).lineTo(rect.x + rect.width, rect.y)
			.lineTo(rect.x + rect.width, rect.y + rect.height).lineTo(rect.x, rect.y + rect.height)
			.close().build();
		try {
			return RetainedRectEntry(retainedPath, SolidPaint.create(color));
		} catch (error:Exception) {
			retainedPath.dispose();
			throw error;
		}
	}

	/** Whether this canvas currently retains any rectangle or wavy-underline resources between updates. */
	internal inline function hasRetainedState():Bool
		return paintedRectCount > 0 || retainedRectCount > 0 || wavyCache != null;

	/** Disposes the paths and paints kept by `retainRectangles` (including cached wavy underlines). */
	public function releaseRetained():Void {
		disposeRects(paintedRects);
		disposeRects(retainedRects);
		paintedRectCount = 0;
		retainedRectCount = 0;
		var cache = wavyCache;
		if (cache != null) {
			cache.dispose();
			wavyCache = null;
		}
	}

	// Keeps what the last update drew for the next one, and disposes what it did not draw.
	function sweepRetained():Void {
		var unused = retainedRects;
		if (unused == null) return;
		if (retainedRectCount > 0) disposeRects(unused);
		retainedRects = paintedRects;
		paintedRects = unused;
		retainedRectCount = paintedRectCount;
		paintedRectCount = 0;
	}

	static function disposeRects(entries:Null<Map<PaintedRect, RetainedRectEntry>>):Void {
		if (entries == null) return;
		for (entry in entries) {
			entry.path.dispose();
			entry.paint.dispose();
		}
		entries.clear();
	}

	/** Adds a filled rectangle when its bounds and color are valid. */
	public function fillRectIfPositive(rect:Rect, color:Color):Bool {
		if (rect.width <= 0.0 || rect.height <= 0.0)
			return false;
		fillRect(rect, color);
		return true;
	}

	/** Inset rectangular border; device alignment is resolved after all transforms.
	 * Width zero requests a one-device-pixel hairline, independent of zoom.
	 * Axis-aligned borders use equal whole-pixel thickness on opposite sides.
	 * Rotated/skewed borders retain vector antialiasing.
	 */
	public function drawRectBorder(rect:Rect, width:Float, color:Color):Void {
		if (!rect.x.isFinite() || !rect.y.isFinite() || !rect.width.isFinite()
			|| !rect.height.isFinite() || rect.width <= 0.0 || rect.height <= 0.0 || !width.isFinite()
			|| width < 0.0) {
			throw Exception("Rectangular border requires finite positive bounds, nonnegative width, and a color");
		}
		commands.drawRectBorder(rect, width, color);
	}

	/** Adds a rounded solid rectangle and retains its temporary path and paint. */
	public function fillRoundedRect(rect:Rect, radius:Float, color:Color):Void {
		if (rect.width <= 0.0 || rect.height <= 0.0 || !radius.isFinite() || radius < 0.0)
			throw Exception("Rounded rectangle requires positive bounds, a finite radius, and a color");
		var path = rectanglePathBuilder.clear().roundRect(rect.x, rect.y, rect.width, rect.height, radius).build();
		fillTransient(path, color);
	}

	/**
	 * Adds one gradient-filled rectangle and retains its temporary resources through update.
	 * Gradient endpoints use the same user coordinate space as `rect`.
	 */
	public function fillLinearGradientRect(rect:Rect, startX:Float, startY:Float,
			endX:Float, endY:Float, stops:Array<GradientStop>):Void {
		if (rect.width <= 0.0 || rect.height <= 0.0)
			throw Exception("Gradient rectangle requires positive bounds");
		var path = rectanglePathBuilder.clear().moveTo(rect.x, rect.y).lineTo(rect.x + rect.width, rect.y)
			.lineTo(rect.x + rect.width, rect.y + rect.height).lineTo(rect.x, rect.y + rect.height)
			.close().build();
		fillLinearGradientTransient(path, startX, startY, endX, endY, stops);
	}

	/**
	 * Fills a transient path with a linear gradient and retains its temporary resources through update.
	 */
	public function fillLinearGradientTransient(path:Path, startX:Float, startY:Float,
			endX:Float, endY:Float, stops:Array<GradientStop>):Void {
		if (path == null || path.isDisposed())
			throw Exception("Transient gradient fill requires a live path");
		try {
			var paint = LinearGradientPaint.create(startX, startY, endX, endY, stops);
			try {
				fill(path, paint);
				transientResources.push(path);
				transientResources.push(paint);
			} catch (error:Exception) {
				paint.dispose();
				throw error;
			}
		} catch (error:Exception) {
			path.dispose();
			throw error;
		}
	}

	/** Draws `image` stretched to `rect`. */
	public function drawImage(image:Image, rect:Rect):Void
		commands.drawImage(image, rect.x, rect.y, rect.width, rect.height);

	/** Composites an offscreen graphics surface into this canvas. */
	public function drawSurface(surface:GraphicsSurface, rect:Rect):Void
		commands.drawSurface(surface, rect.x, rect.y, rect.width, rect.height);

	/**
	 * Paints a rounded-rectangle shadow directly with the native geometry renderer.
	 * `blurRadius` follows CSS box-shadow semantics and is encoded as Gaussian
	 * sigma = blurRadius / 2 so the falloff matches across backends.
	 */
	public function drawBoxShadow(rect:Rect, offsetX:Float, offsetY:Float, blurRadius:Float,
			spread:Float, radii:Array<Float>, color:Color):Void {
		if (rect.width <= 0.0 || rect.height <= 0.0 || !offsetX.isFinite() || !offsetY.isFinite()
			|| !blurRadius.isFinite() || blurRadius < 0.0 || !spread.isFinite() || radii == null
			|| radii.length != 4) {
			throw Exception("Box shadow requires positive bounds, finite parameters, four radii, and a color");
		}
		for (radius in radii) {
			if (!radius.isFinite() || radius < 0.0)
				throw Exception("Box shadow radii must be finite and non-negative");
		}
		commands.drawBoxShadow(rect.x, rect.y, rect.width, rect.height, offsetX, offsetY,
			blurRadius / 2.0, spread, radii, color);
	}

	/** Draws a laid-out text at (`x`, `y`), its top left corner. */
	public function drawText(layout:TextLayout, x:Float, y:Float):Void
		commands.drawText(layout, x, y);

	/**
	 * Runs `action` into a layer that is composited at `opacity`, with `mode`, `effects`, `mask` and
	 * `backdropEffects`, when it ends.
	 */
	public function withLayer(opacity:Float, action:(Canvas) -> Void, mode:CompositeMode = CompositeMode.SourceOver,
			?bounds:Rect, ?effects:EffectChain, ?mask:Mask, ?backdropEffects:EffectChain):Void {
		beginLayer(opacity, mode, bounds, effects, mask, backdropEffects);
		defer endLayer();
		action(this);
	}

	/**
	 * Opens a layer, as `withLayer` does; `endLayer` composites it. Throws when `opacity` is outside 0..1 or `bounds`
	 * is not finite.
	 */
	public function beginLayer(opacity:Float, mode:CompositeMode = CompositeMode.SourceOver,
			?bounds:Rect, ?effects:EffectChain, ?mask:Mask, ?backdropEffects:EffectChain):Void {
		if (opacity < 0.0 || opacity > 1.0)
			throw Exception("Canvas layer opacity must be in the range 0..1");
		if (bounds != null && (!bounds.x.isFinite() || !bounds.y.isFinite() || !bounds.width.isFinite()
			|| !bounds.height.isFinite() || bounds.width <= 0.0 || bounds.height <= 0.0)) {
			throw Exception("Canvas layer bounds must be finite and positive");
		}
		commands.beginLayer(opacity, mode, bounds, effects, mask, backdropEffects);
		openLayers++;
	}

	/** Composites the innermost open layer. Throws when none is open. */
	public function endLayer():Void {
		if (openLayers == 0)
			throw Exception("Canvas endLayer without a matching beginLayer");
		commands.endLayer();
		openLayers--;
	}

	/** Commits this canvas to a retained display list. */
	public function update(displayList:DisplayList):Void
		displayList.update(this);

	@:allow(haxeon.canvas.DisplayList)
	private function submitTo(list:nkcanvas_display_list):Void {
		if (openLayers != 0)
			throw Exception("Canvas update with an open layer");
		try {
			CanvasResult.check(commands.submit(list), "displayList.update");
		} catch (error:Exception) {
			releaseTransientResources();
			throw error;
		}
		releaseTransientResources();
	}

	function releaseTransientResources():Void {
		for (resource in transientResources)
			resource.dispose();
		transientResources.truncate(0);
	}
}

private class CanvasState {
	public var a:Float;
	public var b:Float;
	public var c:Float;
	public var d:Float;
	public var tx:Float;
	public var ty:Float;

	public function new() {
		a = 1.0;
		b = 0.0;
		c = 0.0;
		d = 1.0;
		tx = 0.0;
		ty = 0.0;
	}

	public function reset():Void {
		a = 1.0;
		b = 0.0;
		c = 0.0;
		d = 1.0;
		tx = 0.0;
		ty = 0.0;
	}

	public function copyFrom(value:CanvasState):Void {
		a = value.a;
		b = value.b;
		c = value.c;
		d = value.d;
		tx = value.tx;
		ty = value.ty;
	}
}

/** Alpha compositing modes supported by the UI renderer. */
typedef CompositeMode = NativeKitCanvas.CanvasCompositeMode;

/** A rectangle `retainRectangles` keeps the path and paint of: where it is and its color, compared exactly. */
internal struct PaintedRect implements Hashable {

	public function new(final rect:Rect, final color:Color) {}
}

/** Path and paint kept for one rectangle when `Canvas.retainRectangles` is enabled. */
internal class RetainedRectEntry {
	public function new(public final path:Path, public final paint:Paint) {}
}

/** End-cap styles used by Canvas.stroke. */
typedef LineCap = NativeKitCanvas.CanvasLineCap;

/** Join styles used by Canvas.stroke. */
typedef LineJoin = NativeKitCanvas.CanvasLineJoin;

/**
 * Per-canvas bounded LRU cache of wavy underline paths (by quarter-pixel width) and solid paints (by color).
 * Evicted resources are appended to the canvas's `transientResources` so any command already recorded in the current
 * update keeps a live native handle until `submitTo` or `reset`.
 */
private class WavyUnderlineCache implements std.Disposable {
	public static inline final MAX_WIDTH = 4096.0;
	static inline final MAX_WAVES = 512;
	static inline final MAX_PAINTS = 64;

	final waves:IntNodeMap<WavePathEntry> = IntNodeMap(16);
	var waveHead:Null<WavePathEntry> = null;
	var waveTail:Null<WavePathEntry> = null;
	var waveCount = 0;

	var paintHead:Null<WavePaintEntry> = null;
	var paintTail:Null<WavePaintEntry> = null;
	var paintCount = 0;

	public function new() {}

	public function wave(key:Int, build:(PathBuilder, Float) -> PathBuilder, builder:PathBuilder,
			transient:Array<CanvasResource>):Path {
		var cached = waves.get(key);
		if (cached != null) {
			touchWave(cached);
			return cached.path;
		}
		var created = build(builder.clear(), key / 4.0).build();
		if (waveCount >= MAX_WAVES)
			evictWave(transient);
		var entry = WavePathEntry(key, created);
		var head = waveHead;
		entry.next = head;
		if (head != null) head.prev = entry;
		else waveTail = entry;
		waveHead = entry;
		waves.set(key, entry);
		waveCount++;
		return created;
	}

	public function paint(color:Color, transient:Array<CanvasResource>):Paint {
		var cached = paintHead;
		while (cached != null) {
			var k = cached.key;
			if (k.red == color.red && k.green == color.green && k.blue == color.blue && k.alpha == color.alpha) {
				touchPaint(cached);
				return cached.paint;
			}
			cached = cached.next;
		}
		var created:Paint = SolidPaint.create(color);
		if (paintCount >= MAX_PAINTS)
			evictPaint(transient);
		var entry = WavePaintEntry(color, created);
		var head = paintHead;
		entry.next = head;
		if (head != null) head.prev = entry;
		else paintTail = entry;
		paintHead = entry;
		paintCount++;
		return created;
	}

	public function dispose():Void {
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
		paintCount = 0;
		while (paint != null) {
			var next = paint.next;
			paint.prev = null;
			paint.next = null;
			paint.paint.dispose();
			paint = next;
		}
	}

	function touchWave(entry:WavePathEntry):Void {
		if (waveHead == entry) return;
		var prev = entry.prev;
		var next = entry.next;
		if (prev != null) prev.next = next;
		if (next != null) next.prev = prev;
		if (waveTail == entry) waveTail = prev;
		var head = waveHead;
		entry.prev = null;
		entry.next = head;
		if (head != null) head.prev = entry;
		waveHead = entry;
		if (waveTail == null) waveTail = entry;
	}

	function evictWave(transient:Array<CanvasResource>):Void {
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
		if (!victim.path.isDisposed())
			transient.push(victim.path);
	}

	function touchPaint(entry:WavePaintEntry):Void {
		if (paintHead == entry) return;
		var prev = entry.prev;
		var next = entry.next;
		if (prev != null) prev.next = next;
		if (next != null) next.prev = prev;
		if (paintTail == entry) paintTail = prev;
		var head = paintHead;
		entry.prev = null;
		entry.next = head;
		if (head != null) head.prev = entry;
		paintHead = entry;
		if (paintTail == null) paintTail = entry;
	}

	function evictPaint(transient:Array<CanvasResource>):Void {
		var victim = paintTail;
		if (victim == null) return;
		var prev = victim.prev;
		paintTail = prev;
		if (prev != null) prev.next = null;
		else paintHead = null;
		victim.prev = null;
		victim.next = null;
		paintCount--;
		if (!victim.paint.isDisposed())
			transient.push(victim.paint);
	}
}

private class WavePathEntry {
	public var prev:Null<WavePathEntry> = null;
	public var next:Null<WavePathEntry> = null;

	public function new(public final key:Int, public final path:Path) {}
}

private class WavePaintEntry {
	public var prev:Null<WavePaintEntry> = null;
	public var next:Null<WavePaintEntry> = null;

	public function new(public final key:Color, public final paint:Paint) {}
}

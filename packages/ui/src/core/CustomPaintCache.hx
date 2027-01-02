package haxeon.ui.core;

import haxeon.platform.app.PlatformClock;
import haxeon.ui.Canvas;
import haxeon.ui.DisplayList;
import haxeon.ui.IntNodeMap;
import haxeon.ui.LayoutSession;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.RenderNode;
import std.reactive.ReactiveDependencySet;
import std.reactive.ReactiveRuntime;

/**
 * The retained display lists of custom painters, by node id, and their bindings in the layout session. A painter's list
 * is kept while its node's callbacks and decorations, its style's decorations and layer, its size and paint revision
 * are the same, and no reactive value it read as it painted changed; a painter that culls to its visible bounds
 * (`ResolvedLayoutItem.visibleLocalBounds`) is also kept only while they are the same.
 */
internal class CustomPaintCache {
	/** Registered on demand by `onPaint`, `addDecoration`, or `DecorationChain.of` so pure-style apps tree-shake custom paint. */
	@:allow(haxeon.ui.core.UiContext) static var factory:Null<() -> CustomPaintCache> = null;

	@:allow(haxeon.ui.core.RenderNode) @:allow(haxeon.ui.style.DecorationChain)
	static function enable():Void {
		if (factory == null) factory = () -> CustomPaintCache();
	}

	/** Paints a node's own content: the entries call it, as only the cache may. */
	static final paintContent:(RenderNode, Canvas) -> Void = (node, canvas) -> {
		node.paintContent(canvas);
	};

	static inline final MAX_POOLED_CANVASES = 128;

	final entries:IntNodeMap<PaintEntry> = IntNodeMap(64);
	/** Nodes whose painter read a value that changed since it painted. */
	final staleIds:Array<Int> = [];
	// Shared scratch canvas for painters without retained rects/waves; promoted to an entry only when needed.
	var scratchCanvas:Null<Canvas> = null;
	// Composite painters never retain rectangles, so one shared scratch canvas serves every entry.
	var scratchCompositeCanvas:Null<Canvas> = null;
	// Recycled `Canvas` instances (cleared & released) kept for entries that need `retainRectangles`.
	final canvasPool:Array<Canvas> = [];

	/** Called when a painter's read changes, to ask for a frame. */
	public var onStale:Null<() -> Void> = null;
	// The keys of `entries`, which a frame walks without the key array a map's iteration makes.
	final entryIds:Array<Int> = [];
	final stale:Array<Int> = [];

	/** Nodes whose painter ran in the last `update`. */
	public private(set) var painted = 0;

	/** Nodes whose retained list was reused in the last `update`. */
	public private(set) var skipped = 0;

	/** Visible painters with an empty paint plane in the last `update`. */
	public private(set) var empty = 0;

	public function new() {}

	/**
		Paints or reuses the list of each node in `paintNodes`, binds it in `session`, and drops entries whose node is no
		longer a current painter in `currentNodes`. `onPaint` gets each painter's time, except for `uninspected`.
	 **/
	public function update(session:LayoutSession, paintNodes:Array<RenderNode>, currentNodes:IntNodeMap<RenderNode>,
			onPaint:Null<(Int, Float) -> Void>, uninspected:Null<RenderNode>):Void {
		painted = 0;
		skipped = 0;
		empty = 0;
		for (node in paintNodes) {
			var nodeId = node.id.value;
			var hasGeometry = node.hasResolvedGeometry();
			if (hasGeometry && node.cachePolicy != CachePolicy.None) {
				session.setCachePolicy(nodeId,
					node.cachePolicy);
			}
			if (!node.hasPaintHandler() || !hasGeometry || !node.isDrawn()) {
				unbind(session, nodeId);
				continue;
			}
			var resolved = node.resolved;
			if (resolved == null) {
				unbind(session, nodeId);
				continue;
			}
			if (resolved.visible && (resolved.width <= 0.0 || resolved.height <= 0.0)) empty++;
			// A hidden painter records nothing; do not cache that empty result as its content.
			// Keep any existing local list so it can be rebound when the node becomes visible.
			if (!resolved.visible || resolved.width <= 0.0 || resolved.height <= 0.0
				|| resolved.clipBounds.width <= 0.0 || resolved.clipBounds.height <= 0.0) {
				unbind(session, nodeId);
				continue;
			}
			var entry = entries.get(nodeId);
			if (entry == null) {
				entry = PaintEntry(this, nodeId);
				entries.set(nodeId, entry);
				entryIds.push(nodeId);
			}
			var existingList = entry.list;
			var contentReused = existingList != null
				&& canReuse(entry, node, resolved.width, resolved.height, currentNodes);
			if (contentReused && existingList != null) {
				if (entry.hasCommands) {
					if (!entry.bound) {
						session.setCustomPaint(nodeId, existingList);
						entry.bound = true;
					}
					if (node.cachePolicy != CachePolicy.None) {
						session.setCustomPaintCachePolicy(nodeId,
							node.cachePolicy);
					}
				}
			} else {
				var ownedCanvas = entry.canvas;
				var canvas = ownedCanvas;
				if (canvas == null) {
					canvas = acquireScratchCanvas();
				}
				canvas.reset();
				var geometry:ResolvedLayoutItem = cast resolved;
				var inspectionStarted = onPaint == null || node == uninspected ? 0.0 : PlatformClock.now();
				entry.placements.truncate(0);
				ResolvedLayoutItem.placementReads = entry.placements;
				ResolvedLayoutItem.visibleBoundsRead = false;
				try {
					entry.paint(canvas, node, geometry, paintContent);
				} catch (error:Exception) {
					ResolvedLayoutItem.placementReads = null;
					if (ownedCanvas == null) {
						canvas.reset();
						canvas.releaseRetained();
					}
					throw error;
				}
				ResolvedLayoutItem.placementReads = null;
				entry.keepsVisibleBounds = ResolvedLayoutItem.visibleBoundsRead;
				entry.visibleBounds = entry.keepsVisibleBounds ? geometry.visibleLocalBounds() : null;
				var list = entry.list;
				if (list == null) {
					list = DisplayList.create();
					entry.list = list;
				}
				try {
					canvas.update(list);
				} catch (error:Exception) {
					if (ownedCanvas == null) {
						canvas.reset();
						canvas.releaseRetained();
					}
					throw error;
				}
				if (ownedCanvas == null) {
					if (canvas.hasRetainedState()) {
						entry.canvas = canvas;
						scratchCanvas = canvasPool.pop();
					}
				} else if (!canvas.hasRetainedState()) {
					canvas.reset();
					canvas.releaseRetained();
					entry.canvas = null;
					recycleCanvas(canvas);
				}
				if (onPaint != null && node != uninspected) onPaint(nodeId, PlatformClock.now() - inspectionStarted);
				entry.hasCommands = list.info().commandCount > 0;
				if (entry.hasCommands) {
					session.setCustomPaint(nodeId, list);
					entry.bound = true;
				} else {
					session.clearCustomPaint(nodeId);
					entry.bound = false;
				}
				if (entry.hasCommands && node.cachePolicy != CachePolicy.None) {
					session.setCustomPaintCachePolicy(nodeId,
						node.cachePolicy);
				}
				entry.width = geometry.width;
				entry.height = geometry.height;
				entry.inputs = node.paintInputs();
				entry.decorationsKey = node.styleDecorationsKey();
				entry.revision = node.paintRevision;
				painted++;
			}
			updateComposite(session, entry, node, resolved.width, resolved.height);
			if (contentReused) skipped++;
		}
		stale.truncate(0);
		var kept = 0;
		for (index in 0...entryIds.length) {
			var nodeId = entryIds[index];
			if (isCurrentPainter(currentNodes.get(nodeId))) entryIds[kept++] = nodeId;
			else stale.push(nodeId);
		}
		entryIds.resize(kept);
		for (nodeId in stale) {
			unbind(session, nodeId);
			var removed = entries.get(nodeId);
			if (removed != null) {
				var recycled = removed.releaseAndTakeCanvas();
				if (recycled != null) recycleCanvas(recycled);
			}
			entries.remove(nodeId);
		}
	}

	function acquireScratchCanvas():Canvas {
		var canvas = scratchCanvas;
		if (canvas != null) return canvas;
		var pooled = canvasPool.pop();
		if (pooled != null) {
			pooled.retainRectangles = true;
			scratchCanvas = pooled;
			return pooled;
		}
		var created = Canvas();
		created.retainRectangles = true;
		scratchCanvas = created;
		return created;
	}

	function recycleCanvas(canvas:Canvas):Void {
		if (canvasPool.length < MAX_POOLED_CANVASES) canvasPool.push(canvas);
	}

	function clearCanvasPool():Void {
		var scratch = scratchCanvas;
		if (scratch != null) {
			scratch.reset();
			scratch.releaseRetained();
			scratchCanvas = null;
		}
		var composite = scratchCompositeCanvas;
		if (composite != null) {
			composite.reset();
			scratchCompositeCanvas = null;
		}
		canvasPool.truncate(0);
	}

	function updateComposite(session:LayoutSession, entry:PaintEntry, node:RenderNode, width:Float,
			height:Float):Void {
		var nodeId = node.id.value;
		if (!node.hasCompositePaint() || !entry.hasCommands) {
			if (entry.compositeBound) {
				session.clearCustomPaintComposite(nodeId);
				entry.compositeBound = false;
			}
			return;
		}
		var rebuilt = false;
		var compositeList = entry.compositeList;
		if (compositeList == null || !canReuseComposite(entry, node, width, height)) {
			rebuilt = true;
			var compositeCanvas = scratchCompositeCanvas;
			if (compositeCanvas == null) {
				compositeCanvas = Canvas();
				scratchCompositeCanvas = compositeCanvas;
			}
			compositeCanvas.reset();
			defer compositeCanvas.reset();
			node.paintComposite(compositeCanvas);
			if (compositeList == null) {
				compositeList = DisplayList.create();
				entry.compositeList = compositeList;
			}
			compositeCanvas.update(compositeList);
			entry.compositeKey = node.retainedCompositeKey();
			entry.compositeWidth = width;
			entry.compositeHeight = height;
		}
		if (compositeList.info().commandCount > 0) {
			if (rebuilt || !entry.compositeBound) session.setCustomPaintComposite(nodeId, compositeList);
			entry.compositeBound = true;
		} else if (entry.compositeBound) {
			session.clearCustomPaintComposite(nodeId);
			entry.compositeBound = false;
		}
	}

	/** Paints every node again: the painters may be new code. */
	public function forgetLists():Void {
		entries.forEachValue(entry -> {
			entry.inputs = -1;
			entry.compositeKey = null;
		});
		clearCanvasPool();
	}

	/** Whether a painter read a value that changed since it painted. */
	public inline function hasStale():Bool return staleIds.length > 0;

	/** Gives `each` the id of every node whose painter read a value that changed, once. */
	public function takeStale(each:(Int) -> Void):Void {
		if (staleIds.length == 0) return;
		for (nodeId in staleIds) {
			var entry = entries.get(nodeId);
			if (entry == null) continue;
			// A source that may have changed is checked: one that holds its value keeps the list. The check may find it
			// changed, which must not report the entry again.
			var changed = entry.dirty;
			entry.staleReported = false;
			if (changed) each(nodeId);
		}
		staleIds.truncate(0);
	}

	internal function markStale(nodeId:Int):Void {
		var first = staleIds.length == 0;
		staleIds.push(nodeId);
		var request = onStale;
		if (first && request != null) request();
	}

	/** Unbinds and releases every list. */
	public function dispose(session:LayoutSession):Void {
		session.clearCustomPaints();
		entries.forEachValue(entry -> entry.release());
		entries.clear();
		entryIds.truncate(0);
		staleIds.truncate(0);
		clearCanvasPool();
	}

	/** Matches the render traversal's eligibility checks. */
	static function isCurrentPainter(node:Null<RenderNode>):Bool {
		if (node == null || !node.hasPaintHandler()) return false;
		var geometry = node.resolved;
		return geometry != null && geometry.width > 0.0
			&& geometry.height > 0.0 && geometry.clipBounds.width > 0.0 && geometry.clipBounds.height > 0.0;
	}

	static function canReuse(entry:PaintEntry, node:RenderNode, width:Float, height:Float,
			currentNodes:IntNodeMap<RenderNode>):Bool {
		if (entry.dirty || entry.inputs != node.paintInputs() || entry.revision != node.paintRevision
			|| entry.width != width || entry.height != height || entry.decorationsKey != node.styleDecorationsKey()) {
			return false;
		}
		for (placed in entry.placements) {
			var placedNode = currentNodes.get(placed.id);
			var item = placedNode?.resolved;
			if (item == null || item.x != placed.x || item.y != placed.y || item.width != placed.width
				|| item.height != placed.height || !std.Equality.equals(item.transform, placed.transform)
				|| !std.Equality.equals(item.clipBounds, placed.clipBounds)) {
				return false;
			}
		}
		if (!entry.keepsVisibleBounds) return true;
		var item = node.resolved;
		var kept = entry.visibleBounds;
		return item != null && kept != null && std.Equality.equals(item.visibleLocalBounds(), kept);
	}

	static function canReuseComposite(entry:PaintEntry, node:RenderNode, width:Float, height:Float):Bool {
		if (entry.compositeKey != node.retainedCompositeKey()) return false;
		return entry.compositeWidth == width && entry.compositeHeight == height;
	}

	function unbind(session:LayoutSession, nodeId:Int):Void {
		var entry = entries.get(nodeId);
		if (entry == null) return;
		if (entry.bound) {
			session.clearCustomPaint(nodeId);
			entry.bound = false;
		}
		if (entry.compositeBound) {
			session.clearCustomPaintComposite(nodeId);
			entry.compositeBound = false;
		}
	}
}

/** One painter's retained content list and its optional composite list; what it read as it painted are its dependencies. */
@:allow(haxeon.ui.core.CustomPaintCache) private class PaintEntry extends ReactiveDependencySet {
	var staleReported = false;
	/** While it paints: a value it writes then is one it reads at its new version, not a change. */
	var painting = false;
	public var canvas:Null<Canvas>;
	public var list:Null<DisplayList>;
	public var width = -1.0;
	public var height = -1.0;
	/** The node's `paintInputs` it painted, or -1 to paint again. */
	public var inputs = -1;
	public var decorationsKey:Null<String>;
	/** The layout items it mapped to or from the viewport as it painted, its own or other nodes'. */
	public final placements:Array<ResolvedLayoutItem> = [];
	public var keepsVisibleBounds = false;
	public var visibleBounds:Null<Rect>;
	public var revision = 0;
	public var hasCommands = false;
	public var bound = false;
	public var compositeList:Null<DisplayList>;
	public var compositeKey:Null<String>;
	public var compositeWidth = -1.0;
	public var compositeHeight = -1.0;
	public var compositeBound = false;

	public function new(final cache:CustomPaintCache, final nodeId:Int) {
		super();
	}

	/** Paints `node` into `canvas`, with what it reads tracked. */
	public function paint(canvas:Canvas, node:RenderNode, geometry:ResolvedLayoutItem,
			content:(RenderNode, Canvas) -> Void):Void {
		beginDependencies();
		staleReported = false;
		painting = true;
		var frame = ReactiveRuntime.enterTracking(this);
		try {
			canvas.withState(target -> {
				target.resetTransform();
				// Custom painters own only node-local pixels. Nodes with outer ShadowDecoration
				// paint their shadow unclipped in RenderNode.paintContent and clip the rest there.
				if (!node.hasShadowDecoration())
					target.clip(Rect(0.0, 0.0, geometry.width, geometry.height));
				content(node, target);
			});
		} catch (error:Exception) {
			ReactiveRuntime.leaveTracking(frame);
			painting = false;
			failDependencies();
			throw error;
		}
		ReactiveRuntime.leaveTracking(frame);
		painting = false;
		finishDependencies();
	}

	override public function onMaybeStale():Void report();

	override public function onInvalidated():Void report();

	function report():Void {
		if (staleReported || painting) return;
		staleReported = true;
		cache.markStale(nodeId);
	}

	public function release():Void {
		releaseAndTakeCanvas();
	}

	public function releaseAndTakeCanvas():Null<Canvas> {
		clearDependencies();
		placements.truncate(0);
		var canvas = this.canvas;
		this.canvas = null;
		if (canvas != null) {
			canvas.reset();
			canvas.releaseRetained();
		}
		var list = this.list;
		this.list = null;
		list?.dispose();
		var compositeList = this.compositeList;
		this.compositeList = null;
		compositeList?.dispose();
		return canvas;
	}
}

package haxeon.ui.core;

import haxeon.platform.PlatformClock;
import haxeon.ui.Canvas;
import haxeon.ui.DisplayList;
import haxeon.ui.IntNodeMap;
import haxeon.ui.LayoutSession;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.RenderNode;

/** The retained display lists of custom painters, by node id, and their bindings in the layout session. */
internal class CustomPaintCache {
	/** Registered on demand by `onPaint`, `addDecoration`, or `DecorationChain.of` so pure-style apps tree-shake custom paint. */
	@:allow(haxeon.ui.core.UiContext) static var factory:Null<() -> CustomPaintCache> = null;

	@:allow(haxeon.ui.core.RenderNode) @:allow(haxeon.ui.style.DecorationChain)
	static function enable():Void {
		if (factory == null) factory = () -> new CustomPaintCache();
	}

	final entries:IntNodeMap<PaintEntry> = new IntNodeMap(64);
	// The keys of `entries`, which a frame walks without the key array a map's iteration makes.
	final entryIds:Array<Int> = [];
	final stale:Array<Int> = [];

	/** Nodes whose painter ran in the last `update`. */
	public var painted(default, null) = 0;

	/** Nodes whose retained list was reused in the last `update`. */
	public var skipped(default, null) = 0;

	/** Visible painters with an empty paint plane in the last `update`. */
	public var empty(default, null) = 0;

	public function new() {}

	/**
		Paints or reuses the list of each node in `paintNodes`, binds it in `session`, and drops entries whose node is no
		longer a current painter in `currentNodes`. `onPaint` gets each painter's time, except for `uninspected`.
	**/
	public function update(session:LayoutSession, paintNodes:Array<RenderNode>, currentNodes:IntNodeMap<RenderNode>,
			onPaint:Null<Int->Float->Void>, uninspected:Null<RenderNode>):Void {
		painted = 0;
		skipped = 0;
		empty = 0;
		for (node in paintNodes) {
			var nodeId = node.id.value;
			var hasGeometry = node.hasResolvedGeometry();
			if (hasGeometry && node.cachePolicy != CachePolicy.None) session.setCachePolicy(nodeId,
				node.cachePolicy);
			if (!node.hasPaintHandler() || !hasGeometry) {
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
				entry = new PaintEntry();
				entries.set(nodeId, entry);
				entryIds.push(nodeId);
			}
			var existingList = entry.list;
			var contentReused = existingList != null && canReuse(entry, node, resolved.width, resolved.height);
			if (contentReused && existingList != null) {
				if (entry.hasCommands) {
					if (!entry.bound) {
						session.setCustomPaint(nodeId, existingList);
						entry.bound = true;
					}
					if (node.cachePolicy != CachePolicy.None) session.setCustomPaintCachePolicy(nodeId,
						node.cachePolicy);
				}
			} else {
				var canvas = entry.canvas;
				if (canvas == null) {
					canvas = new Canvas();
					canvas.retainRectangles = true;
					entry.canvas = canvas;
				}
				canvas.reset();
				var geometry:ResolvedLayoutItem = cast resolved;
				var inspectionStarted = onPaint == null || node == uninspected ? 0.0 : PlatformClock.now();
				canvas.withState(target -> {
					target.resetTransform();
					// Custom painters own only node-local pixels. Native layout and
					// compositing apply the resolved position, transform, and ancestor
					// clips when the retained list is embedded.
					target.clip(new Rect(0.0, 0.0, geometry.width, geometry.height));
					node.paintContent(target);
				});
				var list = entry.list;
				if (list == null) {
					list = DisplayList.create();
					entry.list = list;
				}
				canvas.update(list);
				if (onPaint != null && node != uninspected) onPaint(nodeId, PlatformClock.now() - inspectionStarted);
				entry.hasCommands = list.info().commandCount > 0;
				if (entry.hasCommands) {
					session.setCustomPaint(nodeId, list);
					entry.bound = true;
				} else {
					session.clearCustomPaint(nodeId);
					entry.bound = false;
				}
				if (entry.hasCommands && node.cachePolicy != CachePolicy.None) session.setCustomPaintCachePolicy(nodeId,
					node.cachePolicy);
				entry.width = geometry.width;
				entry.height = geometry.height;
				entry.key = node.retainedPaintKey();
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
			if (removed != null) removed.release();
			entries.remove(nodeId);
		}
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
			var compositeCanvas = entry.compositeCanvas;
			if (compositeCanvas == null) {
				compositeCanvas = new Canvas();
				entry.compositeCanvas = compositeCanvas;
			}
			compositeCanvas.reset();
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

	/** Paints `nodeId` again next frame: a paint-only change its key does not capture. */
	public function invalidate(nodeId:Int):Void {
		var entry = entries.get(nodeId);
		if (entry != null) entry.key = null;
	}

	/** Paints every node again instead of reusing its list by key: the painters may be new code. */
	public function forgetKeys():Void {
		entries.forEachValue(entry -> {
			entry.key = null;
			entry.compositeKey = null;
		});
	}

	/** Unbinds and releases every list. */
	public function dispose(session:LayoutSession):Void {
		session.clearCustomPaints();
		entries.forEachValue(entry -> entry.release());
		entries.clear();
		entryIds.truncate(0);
	}

	/** Matches the render traversal's eligibility checks. */
	static function isCurrentPainter(node:Null<RenderNode>):Bool {
		if (node == null || !node.hasPaintHandler()) return false;
		var geometry = node.resolved;
		return geometry != null && geometry.width > 0.0
			&& geometry.height > 0.0 && geometry.clipBounds.width > 0.0 && geometry.clipBounds.height > 0.0;
	}

	static function canReuse(entry:PaintEntry, node:RenderNode, width:Float, height:Float):Bool {
		var key = node.retainedPaintKey();
		if (key == null || entry.key == null || entry.key != key) return false;
		if (entry.revision != node.paintRevision) return false;
		return entry.width == width && entry.height == height;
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

/** One painter's retained content list and its optional composite list. */
private class PaintEntry {
	public var canvas:Null<Canvas>;
	public var list:Null<DisplayList>;
	public var width = -1.0;
	public var height = -1.0;
	public var key:Null<String>;
	public var revision = 0;
	public var hasCommands = false;
	public var bound = false;
	public var compositeCanvas:Null<Canvas>;
	public var compositeList:Null<DisplayList>;
	public var compositeKey:Null<String>;
	public var compositeWidth = -1.0;
	public var compositeHeight = -1.0;
	public var compositeBound = false;

	public function new() {}

	public function release():Void {
		var canvas = this.canvas;
		if (canvas != null) {
			canvas.reset();
			canvas.releaseRetained();
		}
		var list = this.list;
		if (list != null) list.dispose();
		var compositeCanvas = this.compositeCanvas;
		if (compositeCanvas != null) compositeCanvas.reset();
		var compositeList = this.compositeList;
		if (compositeList != null) compositeList.dispose();
	}
}

package haxeon.ui.docking;

import haxeon.ui.Point;
import haxeon.ui.core.RenderNode;
import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockWorkspaceModel;

/** Shared tab-drag controller that translates pointer geometry into model docks. */
internal class DockWorkspaceInteraction implements Observable {
	public final model:DockWorkspaceModel;
	public var draggingPanelId(default, null):Null<String>;
	public var preview(default, null):Null<DockDropPreview>;
	/** Where a dragged tab can be dropped; build bookkeeping, not tracked like the drag. */
	public final dropTargets:DockDropTargets = new DockDropTargets();
	var pointerId:Int;

	public function new(model:DockWorkspaceModel) {
		if (model == null)
			throw new Exception("Dock interaction requires a workspace model");
		this.model = model;
		draggingPanelId = null;
		preview = null;
		pointerId = -1;
	}

	public function beginTabDrag(panelId:String, nextPointerId:Int, x:Float, y:Float):Bool {
		if (draggingPanelId != null || panelId == null || !model.isOpen(panelId))
			return false;
		draggingPanelId = panelId;
		pointerId = nextPointerId;
		updatePreview(x, y);
		return true;
	}

	public function moveTabDrag(panelId:String, nextPointerId:Int, x:Float, y:Float):Bool {
		if (draggingPanelId != panelId || pointerId != nextPointerId)
			return false;
		updatePreview(x, y);
		return true;
	}

	public function endTabDrag(panelId:String, nextPointerId:Int, x:Float, y:Float):Bool {
		if (draggingPanelId != panelId || pointerId != nextPointerId)
			return false;
		updatePreview(x, y);
		var selected = preview;
		clearDrag();
		if (selected == null)
			return false;
		// A drag released on its own header is still a valid activation. This
		// keeps pointer-drag capture from swallowing the tab's normal selection.
		if (selected.outer)
			return model.dockOuter(selected.sourcePanelId, selected.zone);
		return selected.sourcePanelId == selected.targetPanelId
			? model.activate(selected.sourcePanelId)
			: model.dock(selected.sourcePanelId, selected.targetPanelId, selected.zone);
	}

	public function cancelTabDrag(panelId:String, nextPointerId:Int):Bool {
		if (draggingPanelId != panelId || pointerId != nextPointerId)
			return false;
		clearDrag();
		return true;
	}

	function updatePreview(x:Float, y:Float):Void {
		var next:Null<DockDropPreview> = null;
		var dragged = draggingPanelId;
		if (dragged != null) {
			// Header targets win over broad panel targets so a center drop can
			// reorder an existing tab group instead of merely appending a tab.
			for (pane in dropTargets.panes) {
				if (pane.released)
					continue;
				for (tabTarget in pane.tabTargets) {
					var tabZone = tabTarget.zoneAt(x, y);
					if (tabZone != null && dropTargets.shown(tabTarget.node) && (dragged == tabTarget.targetPanelId
						|| model.canDock(dragged, tabTarget.targetPanelId, tabZone))) {
						next = new DockDropPreview(dragged, tabTarget.targetPanelId, tabZone);
						break;
					}
				}
				if (next != null)
					break;
			}
			// Outer workspace edge strip docks full-height Left/Right or full-width Top/Bottom.
			if (next == null) {
				var outerZone = dropTargets.outerZoneAt(x, y);
				if (outerZone != null && model.canDockOuter(dragged, outerZone))
					next = new DockDropPreview(dragged, dragged, outerZone, true);
			}
			if (next == null)
				for (pane in dropTargets.panes) {
					var target = pane.target;
					if (pane.released || target == null)
						continue;
					var zone = target.zoneAt(x, y);
					if (zone != null && dropTargets.shown(target.node) && (dragged == target.targetPanelId
						|| model.canDock(dragged, target.targetPanelId, zone))) {
						next = new DockDropPreview(dragged, target.targetPanelId, zone);
						break;
					}
				}
		}
		if (preview == null && next != null || preview != null && !preview.same(next)) {
			preview = next;
		}
	}

	function clearDrag():Void {
		draggingPanelId = null;
		pointerId = -1;
		preview = null;
	}
}

/** The drop targets of each built pane, the hidden ones included. */
internal class DockDropTargets {
	public final panes:Array<DockPaneTargets> = [];
	/** The workspace's root: a target counts while its node is under it. */
	var root:Null<RenderNode> = null;

	public function new() {}

	/** The workspace was built with `next` as its root. */
	public function setRoot(next:RenderNode):Void
		root = next;

	/** Adds the targets of a pane whose body is building; a pane that was built before keeps its place. */
	public function addPane(pane:DockPaneTargets):Void {
		var index = 0;
		while (index < panes.length)
			if (panes[index].released)
				panes.splice(index, 1);
			else
				index++;
		if (panes.indexOf(pane) < 0)
			panes.push(pane);
	}

	public function shown(node:RenderNode):Bool {
		var current:Null<RenderNode> = node;
		while (current != null && current != root)
			current = current.parent;
		return current != null;
	}

	/** Outer-edge drop band width in logical pixels (full-height Left/Right, full-width Top/Bottom). */
	public static inline final OuterEdgeBand:Float = 20.0;

	public function outerZoneAt(x:Float, y:Float):Null<DockDropZone> {
		var node = root;
		if (node == null || !node.hasResolvedGeometry() || !node.containsGlobalPoint(new Point(x, y)))
			return null;
		var bounds = node.globalBounds();
		if (bounds.width < OuterEdgeBand * 4.0 || bounds.height < OuterEdgeBand * 4.0)
			return null;
		var dl = x - bounds.x;
		var dr = (bounds.x + bounds.width) - x;
		var dt = y - bounds.y;
		var db = (bounds.y + bounds.height) - y;
		var bestDist = OuterEdgeBand;
		var result:Null<DockDropZone> = null;
		if (dl >= 0.0 && dl < bestDist) {
			bestDist = dl;
			result = DockDropZone.Left;
		}
		if (dr >= 0.0 && dr < bestDist) {
			bestDist = dr;
			result = DockDropZone.Right;
		}
		if (dt >= 0.0 && dt < bestDist) {
			bestDist = dt;
			result = DockDropZone.Top;
		}
		if (db >= 0.0 && db < bestDist) {
			result = DockDropZone.Bottom;
		}
		return result;
	}
}

/** The drop targets one pane's build made: its panel area and its tab headers. Released with the pane. */
internal class DockPaneTargets implements Disposable {
	public var target(default, null):Null<DockDropTarget> = null;
	public final tabTargets:Array<DockTabDropTarget> = [];
	public var released(default, null):Bool = false;

	public function new() {}

	/** The pane builds again and registers its targets afresh. */
	public function reset():Void {
		target = null;
		tabTargets.truncate(0);
	}

	public function setTarget(next:DockDropTarget):Void
		target = next;

	/** Registers one tab header as a precise before/after reorder target; a header built again replaces its last one. */
	public function addTabTarget(next:DockTabDropTarget):Void {
		for (index in 0...tabTargets.length)
			if (tabTargets[index].targetPanelId == next.targetPanelId) {
				tabTargets[index] = next;
				return;
			}
		tabTargets.push(next);
	}

	/** The pane is unmounted: its targets stop counting. */
	public function dispose():Void {
		released = true;
		reset();
	}
}

/** Current target and zone preview while a dock tab is being dragged. */
internal class DockDropPreview {
	public final sourcePanelId:String;
	public final targetPanelId:String;
	public final zone:DockDropZone;
	public final outer:Bool;

	public function new(sourcePanelId:String, targetPanelId:String, zone:DockDropZone, outer:Bool = false) {
		if (sourcePanelId == null || targetPanelId == null || zone == null)
			throw new Exception("Dock previews require source, target, and zone");
		this.sourcePanelId = sourcePanelId;
		this.targetPanelId = targetPanelId;
		this.zone = zone;
		this.outer = outer;
	}

	public function same(other:Null<DockDropPreview>):Bool
		return other != null && sourcePanelId == other.sourcePanelId && targetPanelId == other.targetPanelId
			&& zone == other.zone && outer == other.outer;
}

/** Resolved render geometry that accepts a dock drop for one panel group. */
internal class DockDropTarget {
	public final targetPanelId:String;
	public final node:RenderNode;

	public function new(targetPanelId:String, node:RenderNode) {
		if (targetPanelId == null || targetPanelId.isEmpty() || node == null)
			throw new Exception("Dock drop targets require a target panel and render node");
		this.targetPanelId = targetPanelId;
		this.node = node;
	}

	public function contains(x:Float, y:Float):Bool
		return node.hasResolvedGeometry() && node.containsGlobalPoint(new Point(x, y));

	public function zoneAt(x:Float, y:Float):Null<DockDropZone> {
		if (!contains(x, y))
			return null;
		var bounds = node.globalBounds();
		if (bounds.width <= 0.0 || bounds.height <= 0.0)
			return DockDropZone.Center;
		var normalizedX = (x - bounds.x) / bounds.width;
		var normalizedY = (y - bounds.y) / bounds.height;
		var edge = 0.25;
		var result = DockDropZone.Center;
		var distance = 1.0;
		if (normalizedX < edge && normalizedX < distance) {
			result = DockDropZone.Left;
			distance = normalizedX;
		}
		if (normalizedX > 1.0 - edge && 1.0 - normalizedX < distance) {
			result = DockDropZone.Right;
			distance = 1.0 - normalizedX;
		}
		if (normalizedY < edge && normalizedY < distance) {
			result = DockDropZone.Top;
			distance = normalizedY;
		}
		if (normalizedY > 1.0 - edge && 1.0 - normalizedY < distance)
			result = DockDropZone.Bottom;
		return result;
	}
}

/** Header geometry used to reorder tabs without materializing another dock. */
internal class DockTabDropTarget {
	public final targetPanelId:String;
	public final node:RenderNode;

	public function new(targetPanelId:String, node:RenderNode) {
		if (targetPanelId == null || targetPanelId.isEmpty() || node == null)
			throw new Exception("Tab drop targets require a target panel and render node");
		this.targetPanelId = targetPanelId;
		this.node = node;
	}

	public function contains(x:Float, y:Float):Bool
		return node.hasResolvedGeometry() && node.containsGlobalPoint(new Point(x, y));

	public function zoneAt(x:Float, y:Float):Null<DockDropZone> {
		if (!contains(x, y))
			return null;
		var bounds = node.globalBounds();
		if (bounds.width <= 0.0)
			return DockDropZone.TabAfter;
		return x < bounds.x + bounds.width * 0.5
			? DockDropZone.TabBefore : DockDropZone.TabAfter;
	}
}

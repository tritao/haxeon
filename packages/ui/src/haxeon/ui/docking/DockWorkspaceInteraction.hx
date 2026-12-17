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
	final targets:Array<DockDropTarget>;
	final tabTargets:Array<DockTabDropTarget>;
	var pointerId:Int;

	public function new(model:DockWorkspaceModel) {
		if (model == null)
			throw new Exception("Dock interaction requires a workspace model");
		this.model = model;
		draggingPanelId = null;
		preview = null;
		targets = [];
		tabTargets = [];
		pointerId = -1;
	}

	/** Replaces render targets after each workspace rebuild. */
	public function beginFrame():Void {
		targets.splice(0, targets.length);
		tabTargets.splice(0, tabTargets.length);
	}

	/** How many drop targets are registered so far, so a retained subtree can record the ones its build adds. */
	public function targetCount():Int
		return targets.length;

	public function tabTargetCount():Int
		return tabTargets.length;

	public function targetsSince(mark:Int):Array<DockDropTarget>
		return targets.slice(mark);

	public function tabTargetsSince(mark:Int):Array<DockTabDropTarget>
		return tabTargets.slice(mark);

	/** Registers the targets a retained subtree recorded, since beginFrame() cleared them and its build did not run. */
	public function replay(recorded:Array<DockDropTarget>, recordedTabs:Array<DockTabDropTarget>):Void {
		for (target in recorded)
			registerTarget(target);
		for (target in recordedTabs)
			registerTabTarget(target);
	}

	/** Registers one tab header as a precise before/after reorder target. */
	public function registerTabTarget(target:DockTabDropTarget):Void {
		if (target == null)
			return;
		for (existing in tabTargets)
			if (existing.targetPanelId == target.targetPanelId && existing.node == target.node)
				return;
		tabTargets.push(target);
	}

	public function registerTarget(target:DockDropTarget):Void {
		if (target == null)
			return;
		for (existing in targets)
			if (existing.node == target.node)
				return;
		targets.push(target);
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
			for (index in 0...tabTargets.length) {
				var tabTarget = tabTargets[tabTargets.length - index - 1];
				var tabZone = tabTarget.zoneAt(x, y);
				if (tabZone != null && (dragged == tabTarget.targetPanelId
					|| model.canDock(dragged, tabTarget.targetPanelId, tabZone))) {
					next = new DockDropPreview(dragged, tabTarget.targetPanelId, tabZone);
					break;
				}
			}
		}
		if (next == null && dragged != null)
			for (index in 0...targets.length) {
				var target = targets[targets.length - index - 1];
				var zone = target.zoneAt(x, y);
				if (zone != null && (dragged == target.targetPanelId
					|| model.canDock(dragged, target.targetPanelId, zone))) {
					next = new DockDropPreview(dragged, target.targetPanelId, zone);
					break;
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

/** Current target and zone preview while a dock tab is being dragged. */
internal class DockDropPreview {
	public final sourcePanelId:String;
	public final targetPanelId:String;
	public final zone:DockDropZone;

	public function new(sourcePanelId:String, targetPanelId:String, zone:DockDropZone) {
		if (sourcePanelId == null || targetPanelId == null || zone == null)
			throw new Exception("Dock previews require source, target, and zone");
		this.sourcePanelId = sourcePanelId;
		this.targetPanelId = targetPanelId;
		this.zone = zone;
	}

	public function same(other:Null<DockDropPreview>):Bool
		return other != null && sourcePanelId == other.sourcePanelId && targetPanelId == other.targetPanelId
			&& zone == other.zone;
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

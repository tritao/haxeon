package haxeon.ui.semantics;

import haxeon.platform.Surface;
import haxeon.ui.Rect;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.WidgetId;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import haxeon.ui.semantics.Semantics.AccessibilityOrientation;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitConstants;
import nativekit.ffi.NativeKitTypes.AccessibilityNode;
import nativekit.ffi.NativeKitTypes.AccessibilityUpdate;
import nativekit.ffi.NativeKitTypes.AccessibilityUpdateFlags;

/** Projects Haxe semantics and resolved geometry into NativeKit's virtual tree. */
internal class AccessibilityBridge implements Disposable {
	/** Multiplies bounds into the surface's native coordinates. */
	public var coordinateScale:Float = 1.0;
	final surface:Surface;
	/** What the native tree holds: the last snapshot sent, by node. */
	var previous:Map<Int, AccessibilitySnapshotNode>;
	/** The scale `previous` was sent with; another scale moves every node's native bounds. */
	var sentScale:Float = 1.0;
	var disposed:Bool;

	/** A bridge publishing to `surface`'s accessibility tree. */
	public function new(surface:Surface) {
		if (surface == null || surface.isDisposed())
			throw "Accessibility projection requires a live NativeKit surface";
		this.surface = surface;
		NativeKit.nk_surface_accessibility_clear_checked(surface.nativeHandle());
		previous = new Map();
		disposed = false;
	}

	/** Builds a stable, parent-first snapshot for the current resolved tree. */
	public static function project(root:Null<RenderNode>, focused:Null<WidgetId>,
			?previous:Map<Int, AccessibilitySnapshotNode>):Array<AccessibilitySnapshotNode> {
		var result:Array<AccessibilitySnapshotNode> = [];
		// The children numbered so far under each semantic parent on the path: a depth-first walk finishes a parent's
		// subtree before its next sibling, so one counter per depth holds them.
		var childCounts:Array<Int> = [0];
		if (root == null)
			return result;
		var semanticRoot = findFocusTrap(root);
		if (semanticRoot == null)
			semanticRoot = root;
		projectNode(semanticRoot, NativeKitConstants.NK_ACCESSIBILITY_ROOT,
			true, focused, result, childCounts, 0, previous);
		return result;
	}

	/**
	 * Sends what changed since the last update, atomically: the nodes that are new or differ, removals, and focus. The
	 * native tree keeps the nodes it is not sent.
	 */
	public function update(root:Null<RenderNode>, focused:Null<WidgetId>):Void {
		ensureLive();
		var snapshot = project(root, focused, previous);
		var requestedFocus = focused == null ? NativeKitConstants.NK_ACCESSIBILITY_ROOT : focused.value;
		var batch = buildUpdate(snapshot, previous, requestedFocus, coordinateScale, coordinateScale != sentScale);
		NativeKit.nk_surface_accessibility_update_with_removed_ids_checked(surface.nativeHandle(),
			batch.nativeUpdate, batch.removedNodeIds);
		var current:Map<Int, AccessibilitySnapshotNode> = new Map();
		for (item in snapshot)
			current.set(item.id, item);
		previous = current;
		sentScale = coordinateScale;
	}

	/**
	 * Builds the atomic NativeKit update that takes a tree holding `previous` to `snapshot`: the records that are new or
	 * differ (every record with `sendAll`), in the snapshot's parent-first order, and the removal of every subtree root
	 * that is gone.
	 */
	public static function buildUpdate(snapshot:Array<AccessibilitySnapshotNode>,
			previous:Map<Int, AccessibilitySnapshotNode>, focus:Int, coordinateScale:Float = 1.0,
			sendAll:Bool = false):AccessibilityUpdateBatch {
		var currentIds:Map<Int, Bool> = new Map();
		for (item in snapshot)
			currentIds.set(item.id, true);
		var nodes:Array<AccessibilityNode> = [];
		for (item in snapshot) {
			var before = previous.get(item.id);
			if (sendAll || before == null || (before != item && !before.sameAs(item)))
				nodes.push(toNativeNode(item, coordinateScale));
		}
		var removed:Array<Int> = [];
		for (id => item in previous) {
			if (!currentIds.exists(id)) {
				// Removal is recursive: a node whose parent goes too leaves with it.
				var parentId = item.parentId;
				if (parentId == NativeKitConstants.NK_ACCESSIBILITY_ROOT || currentIds.exists(parentId))
					removed.push(id);
			}
		}

		var update = new AccessibilityUpdate();
		update.struct_size = AccessibilityUpdate.byteSize();
		update.flags = AccessibilityUpdateFlags.Focus;
		update.set_nodes(nodes);
		update.node_count = nodes.length;
		var removedBytes = haxe.io.Bytes.alloc(removed.length * 4);
		for (index in 0...removed.length) {
			var offset = index * 4;
			var id = removed[index];
			removedBytes.set(offset, id & 0xff);
			removedBytes.set(offset + 1, (id >>> 8) & 0xff);
			removedBytes.set(offset + 2, (id >>> 16) & 0xff);
			removedBytes.set(offset + 3, (id >>> 24) & 0xff);
		}
		update.removed_node_count = 0;
		var focusTarget = NativeKitConstants.NK_ACCESSIBILITY_ROOT;
		for (item in snapshot)
			if (item.id == focus && !item.states.contains(AccessibilityState.Disabled)) {
				focusTarget = item.id;
				break;
			}
		update.focus = focusTarget;
		update.reserved = 0;
		return new AccessibilityUpdateBatch(update, removedBytes, removed.length);
	}

	/** Serializes every record in a semantic snapshot into native ABI structures. */
	public static function buildNodes(snapshot:Array<AccessibilitySnapshotNode>,
			coordinateScale:Float = 1.0):Array<AccessibilityNode> {
		var result:Array<AccessibilityNode> = [];
		for (item in snapshot)
			result.push(toNativeNode(item, coordinateScale));
		return result;
	}

	/** Removes the projected tree if the host surface still exists. */
	public function dispose():Void {
		if (disposed)
			return;
		if (!surface.isDisposed())
			NativeKit.nk_surface_accessibility_clear_checked(surface.nativeHandle());
		disposed = true;
		previous = new Map();
	}

	static function toNativeNode(item:AccessibilitySnapshotNode, coordinateScale:Float = 1.0):AccessibilityNode {
		var node = new AccessibilityNode();
		node.struct_size = AccessibilityNode.byteSize();
		node.id = item.id;
		node.parent_id = item.parentId;
		node.child_index = item.childIndex;
		node.role = item.role;
		node.states = item.states;
		node.actions = item.actions;
		node.reserved0 = 0;
		node.x = item.bounds.x * coordinateScale;
		node.y = item.bounds.y * coordinateScale;
		node.width = item.bounds.width * coordinateScale;
		node.height = item.bounds.height * coordinateScale;
		node.label = item.label;
		node.value = item.value;
		node.numeric_value = item.numericValue;
		node.numeric_minimum = item.numericMinimum;
		node.numeric_maximum = item.numericMaximum;
		node.text_start = item.textStart;
		node.document_length = item.documentLength;
		node.selection_start = item.selectionStart;
		node.selection_end = item.selectionEnd;
		node.set_size = item.setSize;
		node.position_in_set = item.positionInSet;
		node.row_count = item.rowCount;
		node.column_count = item.columnCount;
		node.row_index = item.rowIndex;
		node.column_index = item.columnIndex;
		node.row_span = item.rowSpan;
		node.column_span = item.columnSpan;
		node.hierarchy_level = item.hierarchyLevel;
		node.orientation = item.orientation;
		return node;
	}

	function ensureLive():Void {
		if (disposed)
			throw "Accessibility bridge has been disposed";
		if (surface.isDisposed())
			throw "Accessibility host surface has been disposed";
	}

	static function projectNode(node:RenderNode, semanticParent:Int, ancestorsEnabled:Bool,
			focused:Null<WidgetId>, output:Array<AccessibilitySnapshotNode>, childCounts:Array<Int>, depth:Int,
			previous:Null<Map<Int, AccessibilitySnapshotNode>>):Void {
		if (!node.isDrawn())
			return;
		var explicitlyDisabled = false;
		if (node.semantics != null) {
			var declared:Semantics = cast node.semantics;
			explicitlyDisabled = declared.states.contains(AccessibilityState.Disabled);
		}
		var enabled = ancestorsEnabled && node.enabled && !explicitlyDisabled;
		var nextParent = semanticParent, childDepth = depth;
		if (node.semantics != null) {
			var semantics:Semantics = cast node.semantics;
			var childIndex = childCounts[depth];
			childCounts[depth] = childIndex + 1;
			var states = semantics.states;
			if (node.focusable && enabled)
				states |= AccessibilityState.Focusable;
			if (!enabled) {
				states |= AccessibilityState.Disabled;
				states = states.remove(AccessibilityState.Focusable | AccessibilityState.Focused);
			}
			if (enabled && focused != null && node.id.equals(focused))
				states |= AccessibilityState.Focused;
			var actions = semantics.actions;
			if (node.focusable && enabled)
				actions |= AccessibilityAction.Focus;
			if (!enabled)
				actions = AccessibilityAction.empty();
			var bounds = node.clippedViewportBounds();
			// A node whose projection is what was sent keeps its record: most nodes, most frames.
			var kept = previous == null ? null : previous.get(node.id.value);
			output.push(kept != null && kept.projects(semanticParent, childIndex, states, actions, bounds,
				semantics) ? kept : new AccessibilitySnapshotNode(node.id.value, semanticParent, childIndex,
				semantics.role, states, actions, bounds, semantics));
			nextParent = node.id.value;
			childDepth = depth + 1;
			if (childDepth == childCounts.length) childCounts.push(0);
			else childCounts[childDepth] = 0;
		}
		for (child in node.children)
			projectNode(child, nextParent, enabled, focused, output, childCounts, childDepth, previous);
	}

	static function findFocusTrap(node:Null<RenderNode>):Null<RenderNode> {
		if (node == null || !node.isDrawn())
			return null;
		var result:Null<RenderNode> = node.focusTrap ? node : null;
		for (child in node.children) {
			var nested = findFocusTrap(child);
			if (nested != null)
				result = nested;
		}
		return result;
	}



}

/** Surface-local semantic record ready for projection into NativeKit. */
internal class AccessibilitySnapshotNode {
	/** The node's id. */
	public final id:Int;

	/** Its parent's id, or -1 for the root. */
	public final parentId:Int;

	/** Its index among its parent's children. */
	public final childIndex:Int;

	/** Its role. */
	public final role:AccessibilityRole;

	/** Its states, focus included. */
	public final states:AccessibilityState;

	/** The actions it supports. */
	public final actions:AccessibilityAction;

	/** Its bounds on the surface. */
	public final bounds:Rect;

	/** The semantics it was projected from. */
	public final semantics:Semantics;

	/** Its group's size. */
	public final setSize:Int;

	/** Its position in the group. */
	public final positionInSet:Int;

	/** Its table's rows. */
	public final rowCount:Int;

	/** Its table's columns. */
	public final columnCount:Int;

	/** Its row. */
	public final rowIndex:Int;

	/** Its column. */
	public final columnIndex:Int;

	/** The rows it spans. */
	public final rowSpan:Int;

	/** The columns it spans. */
	public final columnSpan:Int;

	/** Its depth in a tree. */
	public final hierarchyLevel:Int;

	/** Its orientation. */
	public final orientation:AccessibilityOrientation;

	/** Its label, as projected. */
	public final label:Null<String>;

	/** Its value, as projected. */
	public final value:Null<String>;

	/** Its numeric value and range. */
	public final numericValue:Float;

	public final numericMinimum:Float;
	public final numericMaximum:Float;

	/** Where its value starts in its document, and the document's length. */
	public final textStart:Int;

	public final documentLength:Int;

	/** Its selection in the value. */
	public final selectionStart:Int;

	public final selectionEnd:Int;

	/** A projected node. */
	public function new(id:Int, parentId:Int, childIndex:Int, role:AccessibilityRole,
			states:AccessibilityState, actions:AccessibilityAction, bounds:Rect, semantics:Semantics) {
		this.id = id;
		this.parentId = parentId;
		this.childIndex = childIndex;
		this.role = role;
		this.states = states;
		this.actions = actions;
		this.bounds = bounds;
		this.semantics = semantics;
		setSize = semantics.setSize;
		positionInSet = semantics.positionInSet;
		rowCount = semantics.rowCount;
		columnCount = semantics.columnCount;
		rowIndex = semantics.rowIndex;
		columnIndex = semantics.columnIndex;
		rowSpan = semantics.rowSpan;
		columnSpan = semantics.columnSpan;
		hierarchyLevel = semantics.hierarchyLevel;
		orientation = semantics.orientation;
		// Copied: a semantics object can change in place, and the record must keep what was sent.
		label = semantics.label;
		value = semantics.value;
		numericValue = semantics.numericValue;
		numericMinimum = semantics.numericMinimum;
		numericMaximum = semantics.numericMaximum;
		textStart = semantics.textStart;
		documentLength = semantics.documentLength;
		selectionStart = semantics.selectionStart;
		selectionEnd = semantics.selectionEnd;
	}

	/** Whether projecting `semantics` with these values would make this record again. */
	public function projects(parentId:Int, childIndex:Int, states:AccessibilityState, actions:AccessibilityAction,
			bounds:Rect, semantics:Semantics):Bool {
		return this.parentId == parentId && this.childIndex == childIndex && role == semantics.role
			&& this.states == states && this.actions == actions && haxeon.Equality.equals(this.bounds, bounds)
			&& label == semantics.label && value == semantics.value && sameFloat(numericValue, semantics.numericValue)
			&& sameFloat(numericMinimum, semantics.numericMinimum)
			&& sameFloat(numericMaximum, semantics.numericMaximum)
			&& textStart == semantics.textStart && documentLength == semantics.documentLength
			&& selectionStart == semantics.selectionStart && selectionEnd == semantics.selectionEnd
			&& setSize == semantics.setSize && positionInSet == semantics.positionInSet
			&& rowCount == semantics.rowCount && columnCount == semantics.columnCount
			&& rowIndex == semantics.rowIndex && columnIndex == semantics.columnIndex && rowSpan == semantics.rowSpan
			&& columnSpan == semantics.columnSpan && hierarchyLevel == semantics.hierarchyLevel
			&& orientation == semantics.orientation;
	}

	/** Whether the native node for `other` would be this one's: then it need not be sent again. */
	public function sameAs(other:AccessibilitySnapshotNode):Bool {
		return id == other.id && parentId == other.parentId && childIndex == other.childIndex && role == other.role
			&& states == other.states && actions == other.actions && haxeon.Equality.equals(bounds, other.bounds)
			&& label == other.label && value == other.value && sameFloat(numericValue, other.numericValue)
			&& sameFloat(numericMinimum, other.numericMinimum) && sameFloat(numericMaximum, other.numericMaximum)
			&& textStart == other.textStart && documentLength == other.documentLength
			&& selectionStart == other.selectionStart && selectionEnd == other.selectionEnd && setSize == other.setSize
			&& positionInSet == other.positionInSet && rowCount == other.rowCount && columnCount == other.columnCount
			&& rowIndex == other.rowIndex && columnIndex == other.columnIndex && rowSpan == other.rowSpan
			&& columnSpan == other.columnSpan && hierarchyLevel == other.hierarchyLevel
			&& orientation == other.orientation;
	}

	/** NaN, which unset numeric values hold, equals itself here. */
	static inline function sameFloat(a:Float, b:Float):Bool return a == b || Math.isNaN(a) && Math.isNaN(b);
}

/** Complete Haxe-owned input for one native accessibility update call. */
internal class AccessibilityUpdateBatch {
	/** The update passed to NativeKit. */
	public final nativeUpdate:AccessibilityUpdate;
	/** Packed little-endian 32-bit node IDs consumed by the core binding helper. */
	public final removedNodeIds:haxe.io.Bytes;

	/** How many ids `removedNodeIds` holds. */
	public final removedNodeCount:Int;

	/** A batch for one update call. */
	public function new(nativeUpdate:AccessibilityUpdate,
			removedNodeIds:haxe.io.Bytes, removedNodeCount:Int) {
		this.nativeUpdate = nativeUpdate;
		this.removedNodeIds = removedNodeIds;
		this.removedNodeCount = removedNodeCount;
	}
}

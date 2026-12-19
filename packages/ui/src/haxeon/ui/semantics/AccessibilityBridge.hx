package haxeon.ui.semantics;

import haxeon.platform.window.Surface;
import haxeon.ui.IntNodeMap;
import haxeon.ui.Rect;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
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
import std.bytes.Bytes;

/** Projects Haxe semantics and resolved geometry into NativeKit's virtual tree. */
internal class AccessibilityBridge implements Disposable {
	/** Multiplies bounds into the surface's native coordinates. */
	public var coordinateScale:Float = 1.0;
	final surface:Surface;
	/** Whether the native tree holds the records yet: the first send sends them all. */
	var sentOnce:Bool = false;
	/** The scale the records were sent with; another scale moves every node's native bounds. */
	var sentScale:Float = 1.0;
	/** The focus last sent. */
	var sentFocus:Int = NativeKitConstants.NK_ACCESSIBILITY_ROOT;
	/** The records one `send` passes on, kept so that a frame sending nothing allocates nothing. */
	final sending:Array<AccessibilitySnapshotNode> = [];
	// Only synchronous sends borrow this storage. Publicly returned batches own their records.
	final nativeNodes:Array<AccessibilityNode> = [];
	final nativeUpdate = new AccessibilityUpdate();
	var removedIds = Bytes.alloc(0);
	var disposed:Bool;

	/** A bridge publishing to `surface`'s accessibility tree. */
	public function new(surface:Surface) {
		if (surface == null || surface.isDisposed())
			throw new Exception("Accessibility projection requires a live NativeKit surface");
		this.surface = surface;
		NativeKit.nk_surface_accessibility_clear_checked(surface.nativeHandle());
		disposed = false;
	}

	/** Builds a stable, parent-first snapshot for the current resolved tree. */
	public static function project(root:Null<RenderNode>, focused:Null<NodeId>):Array<AccessibilitySnapshotNode> {
		var projection = new AccessibilityProjection();
		projection.update(root, focused, @:privateAccess haxeon.ui.core.FocusManager.searchTrap(root),
			new IntNodeMap(16));
		var snapshot:Array<AccessibilitySnapshotNode> = [];
		projection.parentFirst(true, snapshot);
		return snapshot;
	}

	/**
	 * Sends what `projection`'s last update changed, atomically: the records that are new or differ, the subtrees that
	 * went, and focus; everything the first time, and after the coordinate scale changed, which moves every node. An
	 * update that changed nothing is not sent.
	 */
	public function send(projection:AccessibilityProjection):Void {
		ensureLive();
		var all = !sentOnce || coordinateScale != sentScale;
		var focus = projection.focusTarget();
		projection.parentFirst(all, sending);
		var sent = sending;
		if (!all && sent.length == 0 && projection.removed.length == 0 && focus == sentFocus) return;
		var removed = sentOnce ? projection.removed : [];
		prepareUpdate(nativeUpdate, nativeNodes, sent, focus, coordinateScale);
		removedIds = packRemoved(removed, removedIds);
		NativeKit.nk_surface_accessibility_update_with_removed_ids_checked(surface.nativeHandle(),
			nativeUpdate, removedIds);
		sentOnce = true;
		sentScale = coordinateScale;
		sentFocus = focus;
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
		var sent:Array<AccessibilitySnapshotNode> = [];
		for (item in snapshot) {
			var before = previous.get(item.id);
			if (sendAll || before == null || (before != item && !before.sameAs(item)))
				sent.push(item);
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
		var focusTarget = NativeKitConstants.NK_ACCESSIBILITY_ROOT;
		for (item in snapshot)
			if (item.id == focus && !item.states.contains(AccessibilityState.Disabled)) {
				focusTarget = item.id;
				break;
			}
		var update = new AccessibilityUpdate();
		prepareUpdate(update, [], sent, focusTarget, coordinateScale);
		return new AccessibilityUpdateBatch(update, packRemoved(removed, null), removed.length);
	}

	static function prepareUpdate(update:AccessibilityUpdate, nodes:Array<AccessibilityNode>,
			sent:Array<AccessibilitySnapshotNode>, focus:Int, coordinateScale:Float):Void {
		// Drop obsolete records and their string roots when the batch shrinks.
		if (nodes.length > sent.length) nodes.truncate(sent.length);
		for (index in 0...sent.length) {
			if (index == nodes.length) nodes.push(new AccessibilityNode());
			writeNode(nodes[index], sent[index], coordinateScale);
		}
		update.struct_size = AccessibilityUpdate.byteSize();
		update.flags = AccessibilityUpdateFlags.Focus;
		update.set_nodes(nodes);
		update.node_count = nodes.length;
		update.removed_node_count = 0;
		update.focus = focus;
		update.reserved = 0;
	}

	static function packRemoved(removed:Array<Int>, previous:Null<Bytes>):Bytes {
		// The native caller infers the count from the exact byte length.
		var size = removed.length * 4;
		var removedBytes = previous != null && previous.length == size ? previous : Bytes.alloc(size);
		for (index in 0...removed.length) {
			var offset = index * 4;
			var id = removed[index];
			removedBytes.set(offset, id & 0xff);
			removedBytes.set(offset + 1, (id >>> 8) & 0xff);
			removedBytes.set(offset + 2, (id >>> 16) & 0xff);
			removedBytes.set(offset + 3, (id >>> 24) & 0xff);
		}
		return removedBytes;
	}

	/** Serializes every record in a semantic snapshot into native ABI structures. */
	public static function buildNodes(snapshot:Array<AccessibilitySnapshotNode>,
			coordinateScale:Float = 1.0):Array<AccessibilityNode> {
		var result:Array<AccessibilityNode> = [];
		for (item in snapshot) {
			var node = new AccessibilityNode();
			writeNode(node, item, coordinateScale);
			result.push(node);
		}
		return result;
	}

	/** Removes the projected tree if the host surface still exists. */
	public function dispose():Void {
		if (disposed)
			return;
		if (!surface.isDisposed())
			NativeKit.nk_surface_accessibility_clear_checked(surface.nativeHandle());
		disposed = true;
	}

	static function writeNode(node:AccessibilityNode, item:AccessibilitySnapshotNode, coordinateScale:Float):Void {
		node.struct_size = AccessibilityNode.byteSize();
		node.id = item.id;
		node.parent_id = item.parentId;
		node.child_index = item.childIndex;
		node.role = item.role;
		node.states = item.states;
		node.actions = item.actions;
		node.flags = cast item.flags;
		node.x = item.bounds.x * coordinateScale;
		node.y = item.bounds.y * coordinateScale;
		node.width = item.bounds.width * coordinateScale;
		node.height = item.bounds.height * coordinateScale;
		node.clip_x = item.clip.x * coordinateScale;
		node.clip_y = item.clip.y * coordinateScale;
		node.clip_width = item.clip.width * coordinateScale;
		node.clip_height = item.clip.height * coordinateScale;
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
	}

	function ensureLive():Void {
		if (disposed)
			throw new Exception("Accessibility bridge has been disposed");
		if (surface.isDisposed())
			throw new Exception("Accessibility host surface has been disposed");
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

	/** Its bounds: relative to its parent's top-left corner with `RelativeBounds` in `flags`, else on the surface. */
	public final bounds:Rect;

	/** Its NativeKit node flags (`AccessibilityBridge.RelativeBounds` and the clips). */
	public final flags:Int;

	/**
	 * What it and its relative descendants are clipped to, on the axes its clip flags name, relative to its top-left
	 * corner: its own edges for a node that clips, its parent's for one floating clipped to it.
	 */
	public final clip:Rect;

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

	final valueSource:Null<SemanticsValueSource>;
	final valueRevision:Int;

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
			states:AccessibilityState, actions:AccessibilityAction, bounds:Rect, flags:Int, clip:Rect,
			semantics:Semantics) {
		this.id = id;
		this.parentId = parentId;
		this.childIndex = childIndex;
		this.role = role;
		this.states = states;
		this.actions = actions;
		this.bounds = bounds;
		this.flags = flags;
		this.clip = clip;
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
		valueSource = @:privateAccess semantics.valueSource;
		valueRevision = semantics.currentValueRevision();
		value = semantics.value;
		numericValue = semantics.numericValue;
		numericMinimum = semantics.numericMinimum;
		numericMaximum = semantics.numericMaximum;
		textStart = semantics.textStart;
		documentLength = semantics.documentLength;
		selectionStart = semantics.selectionStart;
		selectionEnd = semantics.selectionEnd;
	}

	/** The fields a difference is likely in, for a verification report. */
	public function describe():String {
		return "parent " + parentId + " role " + role + " states " + states + " flags " + flags + " bounds " + bounds.x
			+ "," + bounds.y + " " + bounds.width + "x" + bounds.height + " clip " + clip.x + "," + clip.y + " "
			+ clip.width + "x" + clip.height + " label " + label;
	}

	/** This record under another order key among its siblings. */
	public function withChildIndex(childIndex:Int):AccessibilitySnapshotNode {
		return new AccessibilitySnapshotNode(id, parentId, childIndex, role, states, actions, bounds, flags, clip,
			semantics);
	}

	/** Whether projecting `semantics` with these values would make this record again. */
	public function projects(parentId:Int, childIndex:Int, states:AccessibilityState, actions:AccessibilityAction,
			bounds:Rect, flags:Int, clip:Rect, semantics:Semantics):Bool {
		return this.parentId == parentId && this.flags == flags && haxeon.Equality.equals(this.clip, clip)
			&& this.childIndex == childIndex
			&& role == semantics.role
			&& this.states == states && this.actions == actions && std.Equality.equals(this.bounds, bounds)
			&& label == semantics.label && sameValueAs(semantics) && sameFloat(numericValue, semantics.numericValue)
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
		return id == other.id && flags == other.flags && haxeon.Equality.equals(clip, other.clip)
			&& parentId == other.parentId && childIndex == other.childIndex
			&& role == other.role
			&& states == other.states && actions == other.actions && std.Equality.equals(bounds, other.bounds)
			&& label == other.label && sameSnapshotValue(other) && sameFloat(numericValue, other.numericValue)
			&& sameFloat(numericMinimum, other.numericMinimum) && sameFloat(numericMaximum, other.numericMaximum)
			&& textStart == other.textStart && documentLength == other.documentLength
			&& selectionStart == other.selectionStart && selectionEnd == other.selectionEnd && setSize == other.setSize
			&& positionInSet == other.positionInSet && rowCount == other.rowCount && columnCount == other.columnCount
			&& rowIndex == other.rowIndex && columnIndex == other.columnIndex && rowSpan == other.rowSpan
			&& columnSpan == other.columnSpan && hierarchyLevel == other.hierarchyLevel
			&& orientation == other.orientation;
	}

	function sameValueAs(other:Semantics):Bool {
		var otherSource = @:privateAccess other.valueSource;
		if (valueSource != null && valueSource == otherSource)
			return valueRevision == other.currentValueRevision();
		return value == other.value;
	}

	function sameSnapshotValue(other:AccessibilitySnapshotNode):Bool {
		if (valueSource != null && valueSource == other.valueSource && valueRevision == other.valueRevision)
			return true;
		return value == other.value;
	}

	/** NaN, which unset numeric values hold, equals itself here. */
	static inline function sameFloat(a:Float, b:Float):Bool return a == b || a.isNaN() && b.isNaN();
}

/** Complete Haxe-owned input for one native accessibility update call. */
internal class AccessibilityUpdateBatch {
	/** The update passed to NativeKit. */
	public final nativeUpdate:AccessibilityUpdate;
	/** Packed little-endian 32-bit node IDs consumed by the core binding helper. */
	public final removedNodeIds:Bytes;

	/** How many ids `removedNodeIds` holds. */
	public final removedNodeCount:Int;

	/** A batch for one update call. */
	public function new(nativeUpdate:AccessibilityUpdate,
			removedNodeIds:Bytes, removedNodeCount:Int) {
		this.nativeUpdate = nativeUpdate;
		this.removedNodeIds = removedNodeIds;
		this.removedNodeCount = removedNodeCount;
	}
}

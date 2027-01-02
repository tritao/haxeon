package haxeon.ui.semantics;

import haxeon.platform.window.Surface;
import haxeon.ui.IntNodeMap;
import haxeon.ui.Rect;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.semantics.Semantics.LiveSemantics;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowConstants;
import nativekit.ffi.NativeKitWindowTypes.AccessibilityNode;
import nativekit.ffi.NativeKitWindowTypes.AccessibilityNodeBuffer;
import nativekit.ffi.NativeKitWindowTypes.AccessibilityUpdate;
import nativekit.ffi.NativeKitWindowTypes.AccessibilityUpdateFlags;
import std.bytes.Bytes;

/** Projects Haxe semantics and resolved geometry into NativeKit's virtual tree. */
internal class AccessibilityBridge implements Disposable {
	/** Multiplies bounds into the surface's native coordinates. */
	public var coordinateScale:Float = 1.0;
	/** Whether the native tree holds the records yet: the first send sends them all. */
	var sentOnce:Bool = false;
	/** The scale the records were sent with; another scale moves every node's native bounds. */
	var sentScale:Float = 1.0;
	/** The focus last sent. */
	var sentFocus:Int = NativeKitWindowConstants.NK_ACCESSIBILITY_ROOT;
	static final EmptyRemoved:Array<Int> = [];
	static final EmptyRemovedBytes:Bytes = Bytes.alloc(0);

	/** The records one `send` passes on, kept so that a frame sending nothing allocates nothing. */
	final sending:Array<AccessibilitySnapshotNode> = [];
	// Only synchronous sends borrow this contiguous buffer; roots are cleared immediately after the call.
	final nativeNodes = new AccessibilityNodeBuffer();
	final nativeUpdate = AccessibilityUpdate();
	var removedIds = EmptyRemovedBytes;
	var disposed:Bool;

	/** A bridge publishing to `surface`'s accessibility tree. */
	public function new(final surface:Surface) {
		if (surface == null || surface.isDisposed())
			throw Exception("Accessibility projection requires a live NativeKit surface");
		NativeKitWindow.nk_surface_accessibility_clear_checked(surface.nativeHandle());
		disposed = false;
	}

	/** Whether the native tree has already received a snapshot at `scale`. */
	public inline function isReadyForScale(scale:Float):Bool
		return sentOnce && sentScale == scale;

	/** Builds a stable, parent-first snapshot for the current resolved tree. */
	@:allow(AccessibilityContract)
	public static function project(root:Null<RenderNode>, focused:Null<NodeId>):Array<AccessibilitySnapshotNode> {
		var projection = AccessibilityProjection();
		projection.update(root, focused, haxeon.ui.core.FocusManager.searchTrap(root),
			IntNodeMap(16));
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
		defer sending.truncate(0);
		var sent = sending;
		if (!all && sent.length == 0 && projection.removed.length == 0 && focus == sentFocus) return;
		var removed = sentOnce ? projection.removed : EmptyRemoved;
		preparePackedUpdate(nativeUpdate, nativeNodes, sent, focus, coordinateScale);
		defer releasePackedNodes(nativeUpdate, nativeNodes);
		removedIds = packRemoved(removed, removedIds);
		NativeKitWindow.nk_surface_accessibility_update_with_removed_ids_checked(surface.nativeHandle(),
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
	@:allow(AccessibilityContract)
	public static function buildUpdate(snapshot:Array<AccessibilitySnapshotNode>,
			previous:Map<Int, AccessibilitySnapshotNode>, focus:Int, coordinateScale:Float = 1.0,
			sendAll:Bool = false):AccessibilityUpdateBatch {
		var currentIds:Map<Int, Bool> = Map();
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
				if (parentId == NativeKitWindowConstants.NK_ACCESSIBILITY_ROOT || currentIds.exists(parentId))
					removed.push(id);
			}
		}
		var focusTarget = NativeKitWindowConstants.NK_ACCESSIBILITY_ROOT;
		for (item in snapshot) {
			if (item.id == focus && !item.states.contains(AccessibilityState.Disabled)) {
				focusTarget = item.id;
				break;
			}
		}
		var update = AccessibilityUpdate();
		preparePackedUpdate(update, new AccessibilityNodeBuffer(sent.length), sent, focusTarget, coordinateScale);
		return AccessibilityUpdateBatch(update, packRemoved(removed, null), removed.length);
	}

	static function preparePackedUpdate(update:AccessibilityUpdate, nodes:AccessibilityNodeBuffer,
			sent:Array<AccessibilitySnapshotNode>, focus:Int, coordinateScale:Float):Void {
		nodes.resize(sent.length);
		for (index in 0...sent.length)
			writeBufferedNode(nodes, index, sent[index], coordinateScale);
		update.struct_size = AccessibilityUpdate.byteSize();
		update.flags = AccessibilityUpdateFlags.Focus;
		update.set_nodes_packed(nodes);
		update.removed_node_count = 0;
		update.focus = focus;
		update.reserved = 0;
	}

	/** Clears string roots on borrowed packed nodes and resets the active length once the native call returns. */
	static function releasePackedNodes(update:AccessibilityUpdate, nodes:AccessibilityNodeBuffer):Void {
		nodes.clear();
		update.node_count = 0;
	}

	static function packRemoved(removed:Array<Int>, previous:Null<Bytes>):Bytes {
		// The native caller infers the count from the exact byte length.
		var size = removed.length * 4;
		if (size == 0)
			return EmptyRemovedBytes;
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
	@:allow(AccessibilityContract)
	public static function buildNodes(snapshot:Array<AccessibilitySnapshotNode>,
			coordinateScale:Float = 1.0):Array<AccessibilityNode> {
		var result:Array<AccessibilityNode> = [];
		for (item in snapshot) {
			var node = AccessibilityNode();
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
			NativeKitWindow.nk_surface_accessibility_clear_checked(surface.nativeHandle());
		disposed = true;
	}

	static function writeBufferedNode(nodes:AccessibilityNodeBuffer, index:Int, item:AccessibilitySnapshotNode,
			coordinateScale:Float):Void {
		nodes.set_struct_size(index, AccessibilityNode.byteSize());
		nodes.set_id(index, item.id);
		nodes.set_parent_id(index, item.parentId);
		nodes.set_child_index(index, item.childIndex);
		nodes.set_role(index, item.role);
		nodes.set_states(index, item.states);
		nodes.set_actions(index, item.actions);
		nodes.set_flags(index, cast item.flags);
		nodes.set_x(index, item.bounds.x * coordinateScale);
		nodes.set_y(index, item.bounds.y * coordinateScale);
		nodes.set_width(index, item.bounds.width * coordinateScale);
		nodes.set_height(index, item.bounds.height * coordinateScale);
		nodes.set_clip_x(index, item.clip.x * coordinateScale);
		nodes.set_clip_y(index, item.clip.y * coordinateScale);
		nodes.set_clip_width(index, item.clip.width * coordinateScale);
		nodes.set_clip_height(index, item.clip.height * coordinateScale);
		nodes.set_label(index, item.label);
		nodes.set_value(index, item.value);
		nodes.set_numeric_value(index, item.numericValue);
		nodes.set_numeric_minimum(index, item.semantics.numericMinimum);
		nodes.set_numeric_maximum(index, item.numericMaximum);
		nodes.set_text_start(index, item.textStart);
		nodes.set_document_length(index, item.documentLength);
		nodes.set_selection_start(index, item.selectionStart);
		nodes.set_selection_end(index, item.selectionEnd);
		nodes.set_set_size(index, item.semantics.setSize);
		nodes.set_position_in_set(index, item.semantics.positionInSet);
		nodes.set_row_count(index, item.semantics.rowCount);
		nodes.set_column_count(index, item.semantics.columnCount);
		nodes.set_row_index(index, item.semantics.rowIndex);
		nodes.set_column_index(index, item.semantics.columnIndex);
		nodes.set_row_span(index, item.semantics.rowSpan);
		nodes.set_column_span(index, item.semantics.columnSpan);
		nodes.set_hierarchy_level(index, item.semantics.hierarchyLevel);
		nodes.set_orientation(index, item.semantics.orientation);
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
		node.numeric_minimum = item.semantics.numericMinimum;
		node.numeric_maximum = item.numericMaximum;
		node.text_start = item.textStart;
		node.document_length = item.documentLength;
		node.selection_start = item.selectionStart;
		node.selection_end = item.selectionEnd;
		node.set_size = item.semantics.setSize;
		node.position_in_set = item.semantics.positionInSet;
		node.row_count = item.semantics.rowCount;
		node.column_count = item.semantics.columnCount;
		node.row_index = item.semantics.rowIndex;
		node.column_index = item.semantics.columnIndex;
		node.row_span = item.semantics.rowSpan;
		node.column_span = item.semantics.columnSpan;
		node.hierarchy_level = item.semantics.hierarchyLevel;
		node.orientation = item.semantics.orientation;
	}

	function ensureLive():Void {
		if (disposed)
			throw Exception("Accessibility bridge has been disposed");
		if (surface.isDisposed())
			throw Exception("Accessibility host surface has been disposed");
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

	/** What those semantics read while the node is shown, if anything. */
	public final live:Null<LiveSemantics>;

	/** Its label, as projected. */
	public final label:Null<String>;

	/** Its value, as projected: read from its live source, if it has one, when the record was made. */
	public final value:Null<String>;

	/** Its range's value and maximum, as projected: read from its live source, if it has one. */
	public final numericValue:Float;

	public final numericMaximum:Float;

	/** The length of the document its value is part of, in code points. */
	public final documentLength:Int;

	/** Where its value starts in that document and what is selected there, read when the value was. */
	public final textStart:Int;

	public final selectionStart:Int;
	public final selectionEnd:Int;

	/** Its value source's revision when the value was read. */
	final readRevision:Int;

	/** A projected node. */
	public function new(id:Int, parentId:Int, childIndex:Int, role:AccessibilityRole,
			states:AccessibilityState, actions:AccessibilityAction, bounds:Rect, flags:Int, clip:Rect,
			semantics:Semantics, live:Null<LiveSemantics>) {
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
		this.live = live;
		label = semantics.label;
		// The sources are read now: a record keeps what was sent.
		var source = live?.value;
		readRevision = source == null ? 0 : source.value.semanticsValueRevision();
		value = LiveSemantics.readValue(live, semantics.value);
		documentLength = LiveSemantics.readDocumentLength(live, value);
		textStart = LiveSemantics.readTextStart(live, semantics.textStart);
		selectionStart = LiveSemantics.readSelectionStart(live, semantics.selectionStart);
		selectionEnd = LiveSemantics.readSelectionEnd(live, semantics.selectionEnd);
		numericValue = LiveSemantics.readRangeValue(live, semantics.numericValue);
		numericMaximum = LiveSemantics.readRangeMaximum(live, semantics.numericMaximum);
	}

	/** The fields a difference is likely in, for a verification report. */
	public function describe():String {
		return "parent " + parentId + " role " + role + " states " + states + " flags " + flags + " bounds " + bounds.x
			+ "," + bounds.y + " " + bounds.width + "x" + bounds.height + " clip " + clip.x + "," + clip.y + " "
			+ clip.width + "x" + clip.height + " label " + label;
	}

	/** This record under another order key among its siblings. */
	public function withChildIndex(childIndex:Int):AccessibilitySnapshotNode {
		return AccessibilitySnapshotNode(id, parentId, childIndex, role, states, actions, bounds, flags, clip,
			semantics, live);
	}

	/** Whether projecting `semantics` and `live` with these values would make this record again. */
	public function projects(parentId:Int, childIndex:Int, states:AccessibilityState, actions:AccessibilityAction,
			bounds:Rect, flags:Int, clip:Rect, semantics:Semantics, live:Null<LiveSemantics>):Bool {
		return this.parentId == parentId && this.flags == flags && std.Equality.equals(this.clip, clip)
			&& this.childIndex == childIndex && this.states == states && this.actions == actions
			&& std.Equality.equals(this.bounds, bounds) && this.semantics == semantics && readsAgain(live);
	}

	/** Whether the native node for `other` would be this one's: then it need not be sent again. */
	public function sameAs(other:AccessibilitySnapshotNode):Bool {
		return id == other.id && flags == other.flags && std.Equality.equals(clip, other.clip)
			&& parentId == other.parentId && childIndex == other.childIndex && role == other.role
			&& states == other.states && actions == other.actions && std.Equality.equals(bounds, other.bounds)
			&& semantics == other.semantics && sameReadings(other);
	}

	/**
	 * Whether reading `live` now would give what this record read. A value from the same source is compared by revision,
	 * without assembling it; a range is read again, as reading it costs nothing.
	 */
	function readsAgain(live:Null<LiveSemantics>):Bool {
		var read = this.live;
		if (read == null || live == null)
			return read == null && live == null;
		if (read.value != live.value || read.range != live.range)
			return false;
		var source = live.value;
		// The selection moves without the value changing.
		if (source != null && (readRevision != source.value.semanticsValueRevision()
			|| selectionStart != source.value.semanticsSelectionStart()
			|| selectionEnd != source.value.semanticsSelectionEnd())) {
			return false;
		}
		var range = live.range;
		return range == null || (sameFloat(numericValue, range.value.semanticsRangeValue())
			&& sameFloat(numericMaximum, range.value.semanticsRangeMaximum()));
	}

	/** Whether `other` read what this record read. */
	function sameReadings(other:AccessibilitySnapshotNode):Bool {
		var read = live, otherRead = other.live;
		var sameSource = read != null && otherRead != null && read.value != null && read.value == otherRead.value
			&& readRevision == other.readRevision;
		return (sameSource || value == other.value) && documentLength == other.documentLength
			&& textStart == other.textStart && selectionStart == other.selectionStart
			&& selectionEnd == other.selectionEnd
			&& sameFloat(numericValue, other.numericValue) && sameFloat(numericMaximum, other.numericMaximum);
	}

	/** NaN, which a range source may read, equals itself here. */
	static inline function sameFloat(a:Float, b:Float):Bool return a == b || (a.isNaN() && b.isNaN());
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

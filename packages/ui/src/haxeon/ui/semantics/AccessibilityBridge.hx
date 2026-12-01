package haxeon.ui.semantics;

import haxeon.platform.Surface;
import haxeon.ui.Point;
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
		// The projected nodes whose order keys are not given yet, by parent: a depth-first walk finishes a parent's
		// subtree before its next sibling, so they form a stack.
		var siblings:Array<Int> = [];
		if (root == null)
			return result;
		var semanticRoot = findFocusTrap(root);
		if (semanticRoot == null)
			semanticRoot = root;
		projectNode(semanticRoot, NativeKitConstants.NK_ACCESSIBILITY_ROOT, 0.0, 0.0, true, false, focused, result,
			siblings, previous);
		orderSiblings(result, siblings, 0);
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

	/**
	 * How the bounds NativeKit resolves from what was sent differ from the clipped bounds layout gives each projected
	 * node, or null when they agree: a check of the relative encoding for retention verification. NativeKit's rule
	 * (`accessibility_bounds` in core/accessibility_tree.hpp) is applied here, then the viewport's clip, which the window
	 * applies on the platform side.
	 */
	public function differenceFromLayout(nodesById:Map<Int, RenderNode>, viewportWidth:Float,
			viewportHeight:Float):Null<String> {
		for (id => record in previous) {
			var node = nodesById.get(id);
			if (node == null) return "accessibility node " + id + " is not in the tree";
			var expected = node.clippedViewportBounds();
			var resolved = resolvedBounds(record, previous);
			var left = Math.max(resolved.x, 0.0), top = Math.max(resolved.y, 0.0);
			var right = Math.min(resolved.x + resolved.width, viewportWidth);
			var bottom = Math.min(resolved.y + resolved.height, viewportHeight);
			var width = Math.max(0.0, right - left), height = Math.max(0.0, bottom - top);
			var bothEmpty = (width <= 0.0 || height <= 0.0) && (expected.width <= 0.0 || expected.height <= 0.0);
			if (!bothEmpty && (Math.abs(left - expected.x) > 0.01 || Math.abs(top - expected.y) > 0.01
				|| Math.abs(width - expected.width) > 0.01 || Math.abs(height - expected.height) > 0.01))
				return "accessibility node " + id + " resolves to " + left + "," + top + " " + width + "x" + height
					+ ", layout clips it to " + expected.x + "," + expected.y + " " + expected.width + "x"
					+ expected.height;
		}
		return null;
	}

	/** Where NativeKit places `record` on the surface, as `accessibility_bounds` resolves it. */
	static function resolvedBounds(record:AccessibilitySnapshotNode, records:Map<Int, AccessibilitySnapshotNode>):Rect {
		var space = spaceOf(record, records);
		var spaceX = space.x, spaceY = space.y;
		var left = Math.NEGATIVE_INFINITY, top = Math.NEGATIVE_INFINITY;
		var right = Math.POSITIVE_INFINITY, bottom = Math.POSITIVE_INFINITY;
		var at = record;
		while (at.flags & RelativeBounds != 0) {
			var parent = records.get(at.parentId);
			if (parent == null) break;
			at = parent;
			var origin = spaceOf(at, records);
			if (at.flags & ClipsChildrenHorizontally != 0) {
				left = Math.max(left, origin.x + at.bounds.x);
				right = Math.min(right, origin.x + at.bounds.x + at.bounds.width);
			}
			if (at.flags & ClipsChildrenVertically != 0) {
				top = Math.max(top, origin.y + at.bounds.y);
				bottom = Math.min(bottom, origin.y + at.bounds.y + at.bounds.height);
			}
		}
		var x = Math.max(spaceX + record.bounds.x, left), y = Math.max(spaceY + record.bounds.y, top);
		return new Rect(x, y, Math.max(0.0, Math.min(spaceX + record.bounds.x + record.bounds.width, right) - x),
			Math.max(0.0, Math.min(spaceY + record.bounds.y + record.bounds.height, bottom) - y));
	}

	/** The surface-local origin of the space `record`'s bounds are given in. */
	static function spaceOf(record:AccessibilitySnapshotNode, records:Map<Int, AccessibilitySnapshotNode>):Point {
		var x = 0.0, y = 0.0;
		var at = record;
		while (at.flags & RelativeBounds != 0) {
			var parent = records.get(at.parentId);
			if (parent == null) break;
			at = parent;
			x += at.bounds.x;
			y += at.bounds.y;
		}
		return new Point(x, y);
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
		node.flags = cast item.flags;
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

	/** Node flags: bounds relative to the parent node. */
	public static inline final RelativeBounds:Int = 1;

	/** Node flags: relative descendants clipped at its left and right edges. */
	public static inline final ClipsChildrenHorizontally:Int = 2;

	/** Node flags: relative descendants clipped at its top and bottom edges. */
	public static inline final ClipsChildrenVertically:Int = 4;

	/** What a scroll viewport without semantics of its own is projected as. */
	static final scrollAreaSemantics:Semantics = new Semantics(AccessibilityRole.ScrollArea);

	/** What scrolled content, or another clip without semantics of its own, is projected as. */
	static final groupSemantics:Semantics = new Semantics(AccessibilityRole.Group);

	/**
	 * Projects `node` and what is below it under the projected node `semanticParent`, whose top-left corner in viewport
	 * coordinates is `originX`, `originY`. Bounds are relative to the parent node (ADR 0010, section 4), so a scroll
	 * changes the scrolled content's record alone; a node a scroll or clip without semantics holds content under
	 * becomes a node itself (a scroll area, or a group), as its scroll or clip has to be one for the bounds below it to
	 * be relative to it. Below a transform other than a translation, or from a node that escapes its parent's clip,
	 * bounds are surface-local and clipped here instead, as relative bounds could not say where it is.
	 */
	static function projectNode(node:RenderNode, semanticParent:Int, originX:Float, originY:Float,
			ancestorsEnabled:Bool, surfaceLocal:Bool, focused:Null<WidgetId>, output:Array<AccessibilitySnapshotNode>,
			siblings:Array<Int>, previous:Null<Map<Int, AccessibilitySnapshotNode>>):Void {
		if (!node.isDrawn())
			return;
		var style = node.layout.style;
		var transform = style.transform;
		if (transform.a != 1.0 || transform.b != 0.0 || transform.c != 0.0 || transform.d != 1.0
			|| (style.positioning == haxeon.ui.LayoutStyle.LayoutPositioning.Absolute && !style.clipToParent))
			surfaceLocal = true;
		var explicitlyDisabled = false;
		if (node.semantics != null) {
			var declared:Semantics = cast node.semantics;
			explicitlyDisabled = declared.states.contains(AccessibilityState.Disabled);
		}
		var enabled = ancestorsEnabled && node.enabled && !explicitlyDisabled;
		var clips = (style.clipHorizontal ? ClipsChildrenHorizontally : 0)
			| (style.clipVertical ? ClipsChildrenVertically : 0);
		var semantics:Null<Semantics> = node.semantics == null ? null : cast node.semantics;
		// A scroll or clip without semantics is a node only when it holds content: decided once its children are in.
		var synthesized = false;
		if (semantics == null && (clips != 0 || node.layout.scroll != null)) {
			synthesized = true;
			semantics = groupSemantics;
			for (child in node.children)
				if (child.layout.scroll != null) semantics = scrollAreaSemantics;
		}
		if (semantics == null) {
			for (child in node.children)
				projectNode(child, semanticParent, originX, originY, enabled, surfaceLocal, focused, output, siblings,
					previous);
			return;
		}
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
		var world = node.viewportBounds();
		var bounds:Rect, flags:Int;
		if (surfaceLocal) {
			bounds = node.clippedViewportBounds();
			flags = clips;
		} else {
			bounds = new Rect(world.x - originX, world.y - originY, world.width, world.height);
			flags = RelativeBounds | clips;
		}
		// A node whose projection is what was sent keeps its record: most nodes, most frames. It keeps its order key
		// under the same parent too, unless its siblings' order no longer allows it (`orderSiblings`).
		var kept = previous == null ? null : previous.get(node.id.value);
		var key = kept != null && kept.parentId == semanticParent ? kept.childIndex : UnorderedKey;
		var at = output.length;
		output.push(kept != null && kept.projects(semanticParent, key, states, actions, bounds, flags,
			semantics) ? kept : new AccessibilitySnapshotNode(node.id.value, semanticParent, key,
			semantics.role, states, actions, bounds, flags, semantics));
		siblings.push(at);
		var start = siblings.length;
		for (child in node.children)
			projectNode(child, node.id.value, world.x, world.y, enabled, surfaceLocal, focused, output, siblings,
				previous);
		orderSiblings(output, siblings, start);
		if (synthesized && output.length == at + 1) {
			output.pop();
			siblings.pop();
		}
	}

	/** The key of a node new under its parent, before `orderSiblings` gives it one. */
	static inline final UnorderedKey:Int = -1;

	/** Room left between keys given in a run, so a node coming between keeps the others theirs. */
	static inline final KeySpacing:Int = 65536;

	/** Where keys start when a parent's children are numbered afresh: mid-range, with room both ways. */
	static inline final KeyCenter:Int = 1 << 30;

	/** Keys stay below this: Java's signed int carries them on Android. */
	static inline final KeyLimit:Int = 0x7fffffff;

	/**
	 * Gives order keys (`child_index`, which NativeKit only compares) to the siblings `siblings` holds from `start`, the
	 * output positions of one parent's projected children, and drops them from the stack. A sibling keeps the key it was
	 * sent with when the longest increasing run of kept keys holds it; the others take keys in the gaps around them,
	 * beside the kept neighbour when a gap is open-ended, so a window sliding over a list resends the nodes that come
	 * and go alone. A gap too narrow numbers the parent's children afresh.
	 */
	static function orderSiblings(output:Array<AccessibilitySnapshotNode>, siblings:Array<Int>, start:Int):Void {
		var count = siblings.length - start;
		var last = UnorderedKey, ordered = true;
		for (index in start...siblings.length) {
			var key = output[siblings[index]].childIndex;
			if (key <= last) {
				ordered = false;
				break;
			}
			last = key;
		}
		if (ordered) {
			siblings.resize(start);
			return;
		}
		// The longest strictly increasing run of kept keys (patience sorting, with links back).
		var keys = [for (index in start...siblings.length) output[siblings[index]].childIndex];
		var tails:Array<Int> = [], links:Array<Int> = [for (_ in 0...count) -1];
		for (index in 0...count) {
			var key = keys[index];
			if (key == UnorderedKey) continue;
			var low = 0, high = tails.length;
			while (low < high) {
				var middle = (low + high) >> 1;
				if (keys[tails[middle]] < key) low = middle + 1;
				else high = middle;
			}
			if (low > 0) links[index] = tails[low - 1];
			if (low == tails.length) tails.push(index);
			else tails[low] = index;
		}
		var keep = [for (_ in 0...count) false];
		var at = tails.length == 0 ? -1 : tails[tails.length - 1];
		while (at >= 0) {
			keep[at] = true;
			at = links[at];
		}
		var given = [for (index in 0...count) keep[index] ? keys[index] : UnorderedKey];
		if (!fillGaps(given, keep)) {
			var first = KeyCenter - KeySpacing * (count >> 1);
			for (index in 0...count) given[index] = first + KeySpacing * index;
		}
		for (index in 0...count) {
			var position = siblings[start + index];
			var record = output[position];
			if (record.childIndex != given[index]) output[position] = record.withChildIndex(given[index]);
		}
		siblings.resize(start);
	}

	/** Fills `keys` where `keep` is false with increasing keys between the kept ones; false when a gap is too narrow. */
	static function fillGaps(keys:Array<Int>, keep:Array<Bool>):Bool {
		var index = 0, count = keys.length;
		while (index < count) {
			if (keep[index]) {
				index++;
				continue;
			}
			var end = index;
			while (end < count && !keep[end]) end++;
			var missing = end - index;
			var low = index == 0 ? UnorderedKey : keys[index - 1];
			var high = end == count ? KeyLimit : keys[end];
			if (high - low - 1 < missing) return false;
			if (index == 0 && end == count) {
				var first = KeyCenter - KeySpacing * (missing >> 1);
				for (offset in 0...missing) keys[index + offset] = first + KeySpacing * offset;
			} else if (index == 0) {
				var step = Std.int(Math.min(KeySpacing, (high - low - 1) / missing));
				for (offset in 0...missing) keys[index + offset] = high - step * (missing - offset);
			} else if (end == count) {
				var step = Std.int(Math.min(KeySpacing, (high - low - 1) / missing));
				for (offset in 0...missing) keys[index + offset] = low + step * (offset + 1);
			} else {
				var step = Std.int((high - low) / (missing + 1));
				for (offset in 0...missing) keys[index + offset] = low + step * (offset + 1);
			}
			index = end;
		}
		return true;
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

	/** Its bounds: relative to its parent's top-left corner with `RelativeBounds` in `flags`, else on the surface. */
	public final bounds:Rect;

	/** Its NativeKit node flags (`AccessibilityBridge.RelativeBounds` and the clips). */
	public final flags:Int;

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
			states:AccessibilityState, actions:AccessibilityAction, bounds:Rect, flags:Int, semantics:Semantics) {
		this.id = id;
		this.parentId = parentId;
		this.childIndex = childIndex;
		this.role = role;
		this.states = states;
		this.actions = actions;
		this.bounds = bounds;
		this.flags = flags;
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

	/** This record under another order key among its siblings. */
	public function withChildIndex(childIndex:Int):AccessibilitySnapshotNode {
		return new AccessibilitySnapshotNode(id, parentId, childIndex, role, states, actions, bounds, flags, semantics);
	}

	/** Whether projecting `semantics` with these values would make this record again. */
	public function projects(parentId:Int, childIndex:Int, states:AccessibilityState, actions:AccessibilityAction,
			bounds:Rect, flags:Int, semantics:Semantics):Bool {
		return this.parentId == parentId && this.flags == flags && this.childIndex == childIndex
			&& role == semantics.role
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
		return id == other.id && flags == other.flags && parentId == other.parentId && childIndex == other.childIndex
			&& role == other.role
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

package haxeon.ui.core;

import haxeon.ui.IntNodeMap;

/** Haxe-owned focus and keyboard tab traversal policy. */
class FocusManager {
	var root:Null<RenderNode>;
	/** The mounted nodes by ID, the trap focus is held in, and whether `order` and `eligible` are collected. */
	var nodesById:Null<IntNodeMap<RenderNode>> = null;
	var scope:Null<RenderNode> = null;

	/** The focus trap holding focus: the last mounted, drawn one in tree order; null when none does. */
	public var trap:Null<RenderNode> {
		get return scope;
	}

	var collected:Bool = false;
	var order:Array<RenderNode>;
	var eligible:IntNodeMap<RenderNode>;
	var activeTrapId:Null<NodeId>;
	var focusBeforeTrap:Null<NodeId>;

	/**
	 * The widget with keyboard focus, or null for none. `UiContext.focusWidget` and its neighbours move it, sending
	 * the focus events.
	 */
	public private(set) var focusedId:Null<NodeId>;

	internal function new() {
		root = null;
		order = [];
		eligible = IntNodeMap(64);
		activeTrapId = null;
		focusBeforeTrap = null;
		focusedId = null;
	}

	/**
	 * Takes `root`'s tree as the one focus moves in. What a frame needs is decided here: the trap that holds focus, and
	 * whether the focused widget can still take it, found through `nodesById` (the mounted nodes) and its ancestors.
	 * The tab order and the set of eligible widgets are collected only when asked for (ADR 0011): a frame does not walk
	 * the tree for them. `traps` holds the mounted nodes that trap focus.
	 */
	internal function rebuild(root:Null<RenderNode>, ?nodesById:IntNodeMap<RenderNode>,
			?traps:IntNodeMap<RenderNode>):Void {
		// A tree taken without its index (a tool, a test) is indexed here.
		if (nodesById == null || traps == null) {
			var index = IntNodeMap<RenderNode>(64), found = IntNodeMap<RenderNode>(16);
			if (root != null) {
				root.walk(node -> {
					index.set(node.id.value, node);
					if (node.focusTrap) found.set(node.id.value, node);
				});
			}
			nodesById = index;
			traps = found;
		}
		this.root = root;
		this.nodesById = nodesById;
		collected = false;
		if (order.length > 0) order.truncate(0);
		if (eligible.size() > 0) eligible.clear();
		var trap = topTrap(traps);
		if (trap != null) {
			var nextTrapId = trap.id;
			if (activeTrapId == null || !activeTrapId.equals(nextTrapId)) {
				var current = focusedId == null || root == null ? null : nodesById.get(focusedId.value);
				// Replacing an unmounted trap must retain its original return target,
				// rather than saving an item that disappeared with the old popup.
				if ((current == null && activeTrapId == null) || (current != null && !within(current, trap)))
					focusBeforeTrap = focusedId;
				activeTrapId = nextTrapId;
			}
			scope = trap;
		} else {
			scope = null;
			if (activeTrapId != null) {
				activeTrapId = null;
				var before = focusBeforeTrap;
				var restored = before == null ? null : eligibleNode(before);
				if (restored != null) focusedId = restored.id;
				focusBeforeTrap = null;
			}
		}
		var focused = focusedId == null ? null : eligibleNode(focusedId);
		if (trap != null && focused == null) {
			ensureCollected();
			focusedId = order.length == 0 ? null : order[0].id;
		} else if (focusedId != null && focused == null) focusedId = null;
	}

	/** The trap that holds focus: of the mounted, drawn traps, the last in tree order, as a nested one is inside its own. */
	function topTrap(traps:IntNodeMap<RenderNode>):Null<RenderNode> {
		if (traps.size() == 0) return null;
		var nodes = nodesById;
		var best:Null<RenderNode> = null;
		traps.forEach((id, node) -> {
			if (nodes == null || nodes.get(id) != node || !node.isDrawn() || !inTree(node)) return;
			if (best == null || best.precedes(node)) best = node;
		});
		return best;
	}

	/** Whether `node` can take focus now: focusable, drawn, enabled up to the trap or root, and inside the trap if any. */
	function eligibleNow(node:RenderNode):Bool {
		if (!node.focusable || !node.isDrawn()) return false;
		var limit = scope;
		var at:Null<RenderNode> = node;
		while (at != null) {
			if (!at.enabled) return false;
			if (at == limit) return true;
			var parent = at.parent;
			if (parent == null) return limit == null && at == root;
			at = parent;
		}
		return false;
	}

	static function within(node:RenderNode, ancestor:RenderNode):Bool {
		var at:Null<RenderNode> = node;
		while (at != null) {
			if (at == ancestor) return true;
			at = at.parent;
		}
		return false;
	}

	function inTree(node:RenderNode):Bool {
		var at = node;
		while (true) {
			var parent = at.parent;
			if (parent == null) return at == root;
			at = parent;
		}
	}

	/** Collects the eligible widgets and the tab order, once until the tree is taken again. */
	function ensureCollected():Void {
		if (collected) return;
		collected = true;
		order.truncate(0);
		eligible.clear();
		var top = scope ?? root;
		if (top != null) collect(top, true);
	}

	/**
	 * How the kept decisions differ from ones made by walking the tree; null when they do not: the trap found from the
	 * registry against a search of the tree, and each node's eligibility against the collected set.
	 */
	internal function differenceFromWalk():Null<String> {
		var walked = searchTrap(root);
		if (walked != scope) {
			return "the focus trap is " + (scope == null ? "none" : "" + scope.id.value)
				+ ", a search of the tree finds " + (walked == null ? "none" : "" + walked.id.value);
		}
		ensureCollected();
		var nodes = nodesById;
		var diff:Null<String> = null;
		if (nodes != null) {
			nodes.forEach((id, node) -> {
				if (diff == null && inTree(node) && eligibleNow(node) != eligible.exists(id)) {
					diff = "node " + id + " is " + (eligibleNow(node) ? "" : "not ")
						+ "eligible for focus, the collected set says otherwise";
				}
			});
		}
		return diff;
	}

	internal static function searchTrap(node:Null<RenderNode>):Null<RenderNode> {
		if (node == null || !node.isDrawn()) return null;
		var result:Null<RenderNode> = node.focusTrap ? node : null;
		for (child in node.children) {
			var nested = searchTrap(child);
			if (nested != null) result = nested;
		}
		return result;
	}

	/** Lets go of the render tree but keeps focus by ID, so the next rebuild restores it if the widget is still there. */
	internal function releaseTree():Void {
		root = null;
		nodesById = null;
		scope = null;
		collected = false;
		order.truncate(0);
		eligible.clear();
	}

	internal function focus(id:Null<NodeId>):Bool {
		if (id == null) {
			focusedId = null;
			return true;
		}
		var node = eligibleNode(id);
		if (node == null)
			return false;
		focusedId = node.id;
		return true;
	}

	internal function focusNext():Null<NodeId>
		return move(1);

	internal function focusPrevious():Null<NodeId>
		return move(-1);

	/** The focused widget's render node in the current tree, or null. */
	public function focusedNode():Null<RenderNode>
		return focusedId == null ? null : find(focusedId);

	/** Returns a currently eligible node without searching the render tree. */
	public function eligibleNode(id:NodeId):Null<RenderNode> {
		var nodes = nodesById;
		var node = id == null || nodes == null ? null : nodes.get(id.value);
		return node != null && eligibleNow(node) ? node : null;
	}

	/**
		Stand-in for a request whose widget id did not survive a rebuild: the one eligible tree item with this label. Another
		kind of widget with the same label (two Close buttons, a menu item named like a tree key) never matches, and nothing
		is picked when two tree items share the label.
	 **/
	public function eligibleTreeItemByLabel(label:String):Null<RenderNode> {
		ensureCollected();
		var found:Null<RenderNode> = null;
		var ambiguous = false;
		eligible.forEachValue(node -> {
			if (ambiguous) return;
			var semantics = node.semantics;
			if (semantics == null || semantics.role != haxeon.ui.semantics.Semantics.AccessibilityRole.TreeItem
				|| semantics.label != label) {
				return;
			}
			if (found != null) {
				found = null;
				ambiguous = true;
				return;
			}
			found = node;
		});
		return found;
	}

	/** Whether the widget `id` can take focus in the current tree. */
	public function contains(id:NodeId):Bool
		return eligibleNode(id) != null;

	function move(direction:Int):Null<NodeId> {
		// A released tree keeps focus by ID for the rebuild; there is nothing to move it to until then.
		if (root == null) return null;
		ensureCollected();
		if (order.length == 0) {
			focusedId = null;
			return null;
		}
		var current = -1;
		for (index in 0...order.length) {
			if (focusedId != null && order[index].id.equals(focusedId)) {
				current = index;
				break;
			}
		}
		var next = current < 0 ? (direction > 0 ? 0 : order.length - 1) : current + direction;
		if (next < 0)
			next = order.length - 1;
		else if (next >= order.length)
			next = 0;
		focusedId = order[next].id;
		return focusedId;
	}

	function collect(node:RenderNode, ancestorsEnabled:Bool):Void {
		var visible = node.isDrawn();
		var enabled = ancestorsEnabled && node.enabled && visible;
		if (enabled && node.focusable) {
			eligible.set(node.id.value, node);
			if (node.tabIndex >= 0)
				insertOrdered(node);
		}
		if (visible) {
			for (child in node.children)
				collect(child, enabled);
		}
	}

	function insertOrdered(node:RenderNode):Void {
		var index = order.length;
		while (index > 0 && before(node, order[index - 1]))
			index--;
		order.insert(index, node);
	}

	static function before(left:RenderNode, right:RenderNode):Bool {
		if (left.tabIndex > 0 && right.tabIndex == 0)
			return true;
		if (left.tabIndex == 0 && right.tabIndex > 0)
			return false;
		return left.tabIndex > 0 && right.tabIndex > 0 && left.tabIndex < right.tabIndex;
	}

	function find(id:NodeId):Null<RenderNode> {
		var nodes = nodesById;
		var node = id == null || nodes == null ? null : nodes.get(id.value);
		return node != null && inTree(node) ? node : null;
	}
}

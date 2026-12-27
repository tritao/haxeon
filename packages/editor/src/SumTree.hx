package haxeon.editor;

/** Which item a seek stops at when the target falls exactly on an item boundary. */
enum SeekBias {
	/** The first item whose cumulative end reaches the target (`>= target`). */
	Left;

	/** The first item whose cumulative end passes the target (`> target`). */
	Right;
}

/**
 * Persistent (path-copying) B+ tree of items with cached, associative summaries.
 *
 * Any additive projection of the summary (a dimension) can be sought in O(log n).
 * All internal and leaf nodes are immutable once constructed, so edits share
 * unchanged subtrees and `snapshot()` is O(1) with zero copying.
 */
class SumTree<T, S> {
	/** Maximum number of entries per node before splitting. */
	public static inline final maximumChildren:Int = 16;

	static inline final minimumChildren:Int = 8;

	/** Number of leaf items stored in the tree. */
	public var length:Int {
		get return root.count;
	}

	final summarize:(T) -> S;
	final add:(S, S) -> S;
	var root:SumTreeNode<T, S>;

	/** Builds a tree using `summarize`, associative `add`, identity `zero`, and optional initial `items`. */
	public function new(escaping summarize:(T) -> S, escaping add:(S, S) -> S, final zero:S, ?items:Array<T>) {
		this.summarize = summarize;
		this.add = add;
		root = emptyLeaf();
		if (items != null && items.length > 0)
			root = buildRoot(items);
	}

	/** Builds a tree from `items` in O(n). */
	public static function fromArray<T, S>(items:Array<T>, escaping summarize:(T) -> S,
			escaping add:(S, S) -> S, zero:S):SumTree<T, S>
		return SumTree(summarize, add, zero, items);

	/** Returns an O(1) zero-copy persistent snapshot sharing the current root. */
	public function snapshot():SumTree<T, S> {
		var copy = SumTree(summarize, add, zero);
		copy.root = root;
		return copy;
	}

	/** The immutable root node, for callers that descend with allocation-free stack accumulators. */
	public function rootNode():SumTreeNode<T, S>
		return root;

	/** Reports the first broken structural invariant, or null when valid. */
	public function validate():Null<String>
		return validateNode(root, true);

	/** Sum of every item's summary. */
	public function summary():S
		return root.summary;

	/** Returns the item at `index`. Throws when `index` is out of range. */
	public function get(index:Int):T {
		if (index < 0 || index >= root.count)
			throw Exception("Sum tree index is out of range");
		var node = root;
		var remaining = index;
		while (node.height > 0) {
			var children = node.children;
			var next:Null<SumTreeNode<T, S>> = null;
			for (child in children) {
				if (remaining < child.count) {
					next = child;
					break;
				}
				remaining -= child.count;
			}
			if (next == null)
				throw Exception("Sum tree index is out of range");
			node = next;
		}
		return node.items[remaining];
	}

	/** Recomputes cached summaries along the path to `index` via path-copying. */
	public function refresh(index:Int):Void {
		if (index < 0 || index >= root.count)
			throw Exception("Sum tree index is out of range");
		root = refreshIn(root, index);
	}

	/** Returns a new tree whose summaries along the path to `index` are recomputed, leaving this tree unchanged. */
	public function withRefreshed(index:Int):SumTree<T, S> {
		if (index < 0 || index >= root.count)
			throw Exception("Sum tree index is out of range");
		var copy = SumTree(summarize, add, zero);
		copy.root = refreshIn(root, index);
		return copy;
	}

	/** Replaces items `start...end` with `items` in O(log n + items.length) via path-copying. */
	public function replace(start:Int, end:Int, items:Array<T>):Void {
		root = replacedRoot(start, end, items);
	}

	/** Returns a new tree with `start...end` replaced by `items`, leaving this tree unchanged. */
	public function withReplaced(start:Int, end:Int, items:Array<T>):SumTree<T, S> {
		var copy = SumTree(summarize, add, zero);
		copy.root = replacedRoot(start, end, items);
		return copy;
	}

	/** Items `start...end` in order. */
	public function slice(start:Int, end:Int):Array<T> {
		if (start < 0 || end < start || end > root.count)
			throw Exception("Sum tree range is out of range");
		var result:Array<T> = [];
		if (end > start)
			collect(root, 0, start, end, result);
		return result;
	}

	/** Every item in document order. */
	public function toArray():Array<T>
		return slice(0, root.count);

	/** Cursor positioned at the item selected by `target` in `dimension`. */
	public function seek(dimension:(S) -> Float, target:Float,
			bias:SeekBias = SeekBias.Right):SumTreeCursor<T, S> {
		var cursor = SumTreeCursor(this);
		cursor.seek(dimension, target, bias);
		return cursor;
	}

	/** Cursor positioned at the item with the given index. */
	public function cursorAt(index:Int):SumTreeCursor<T, S> {
		var cursor = SumTreeCursor(this);
		cursor.seekIndex(index);
		return cursor;
	}

	/** Position of a dimension target; a null item lies past the last item. */
	public function locate(dimension:(S) -> Float, target:Float, bias:SeekBias):SumTreePosition<T, S> {
		var node = root;
		var accumulated = 0.0;
		var prefix = zero;
		var index = 0;
		var isLeft = bias == SeekBias.Left;
		while (true) {
			if (node.height == 0) {
				var itemIndex = 0;
				for (candidate in node.items) {
					var itemSummary = node.itemSummaries[itemIndex];
					var next = accumulated + dimension(itemSummary);
					if (isLeft ? next >= target : next > target)
						return SumTreePosition(index + itemIndex, candidate, prefix);
					accumulated = next;
					prefix = add(prefix, itemSummary);
					itemIndex++;
				}
				return SumTreePosition(index + node.items.length, null, prefix);
			}
			var found:Null<SumTreeNode<T, S>> = null;
			for (child in node.children) {
				var next = accumulated + dimension(child.summary);
				if (isLeft ? next >= target : next > target) {
					found = child;
					break;
				}
				accumulated = next;
				prefix = add(prefix, child.summary);
				index += child.count;
			}
			if (found == null)
				return SumTreePosition(root.count, null, prefix);
			node = found;
		}
	}

	/** Position of an item index. */
	public function locateIndex(target:Int):SumTreePosition<T, S> {
		if (target < 0 || target > root.count)
			throw Exception("Sum tree index is out of range");
		var node = root;
		var prefix = zero;
		var remaining = target;
		while (true) {
			if (node.height == 0) {
				var limit = remaining.min(node.items.length);
				for (itemIndex in 0...limit)
					prefix = add(prefix, node.itemSummaries[itemIndex]);
				return SumTreePosition(target,
					remaining < node.items.length ? node.items[remaining] : null, prefix);
			}
			var found:Null<SumTreeNode<T, S>> = null;
			for (child in node.children) {
				if (remaining < child.count) {
					found = child;
					break;
				}
				remaining -= child.count;
				prefix = add(prefix, child.summary);
			}
			if (found == null)
				return SumTreePosition(target, null, prefix);
			node = found;
		}
	}

	function replacedRoot(start:Int, end:Int, items:Array<T>):SumTreeNode<T, S> {
		if (start < 0 || end < start || end > root.count)
			throw Exception("Sum tree range is out of range");
		if (start == end && items.length == 0)
			return root;
		var nodes = replaceIn(root, start, end, items);
		if (nodes.length == 0)
			return emptyLeaf();
		while (nodes.length > 1)
			nodes = group(nodes);
		var nextRoot = nodes[0];
		while (nextRoot.height > 0 && nextRoot.children.length == 1)
			nextRoot = nextRoot.children[0];
		return nextRoot;
	}

	function emptyLeaf():SumTreeNode<T, S>
		return SumTreeNode(0, [], [], [], zero, 0);

	function buildRoot(items:Array<T>):SumTreeNode<T, S> {
		var summaries:Array<S> = [];
		for (item in items)
			summaries.push(summarize(item));
		var nodes = chunkLeaves(items, summaries);
		while (nodes.length > 1)
			nodes = group(nodes);
		return nodes[0];
	}

	function leafOf(items:Array<T>, summaries:Array<S>):SumTreeNode<T, S> {
		var total = zero;
		for (itemSummary in summaries)
			total = add(total, itemSummary);
		return SumTreeNode(0, items, summaries, [], total, items.length);
	}

	function internalOf(children:Array<SumTreeNode<T, S>>):SumTreeNode<T, S> {
		var total = zero;
		var count = 0;
		for (child in children) {
			total = add(total, child.summary);
			count += child.count;
		}
		return SumTreeNode(children[0].height + 1, [], [], children, total, count);
	}

	function chunkLeaves(items:Array<T>, summaries:Array<S>):Array<SumTreeNode<T, S>> {
		var result:Array<SumTreeNode<T, S>> = [];
		if (items.length == 0)
			return result;
		var pieces = ((items.length + maximumChildren - 1) / maximumChildren).toInt();
		var start = 0;
		for (piece in 0...pieces) {
			var end = ((items.length * (piece + 1)) / pieces).toInt();
			result.push(leafOf(items.slice(start, end), summaries.slice(start, end)));
			start = end;
		}
		return result;
	}

	function group(nodes:Array<SumTreeNode<T, S>>):Array<SumTreeNode<T, S>> {
		var result:Array<SumTreeNode<T, S>> = [];
		if (nodes.length == 0)
			return result;
		var pieces = ((nodes.length + maximumChildren - 1) / maximumChildren).toInt();
		var start = 0;
		for (piece in 0...pieces) {
			var end = ((nodes.length * (piece + 1)) / pieces).toInt();
			result.push(internalOf(nodes.slice(start, end)));
			start = end;
		}
		return result;
	}

	static inline function sizeOf<T, S>(node:SumTreeNode<T, S>):Int
		return node.height == 0 ? node.items.length : node.children.length;

	function mergeSmall(nodes:Array<SumTreeNode<T, S>>):Array<SumTreeNode<T, S>> {
		var result:Array<SumTreeNode<T, S>> = [];
		for (node in nodes) {
			var last:Null<SumTreeNode<T, S>> = result.length == 0 ? null : result[result.length - 1];
			if (last != null && sizeOf(last) + sizeOf(node) <= maximumChildren
				&& (sizeOf(last) < minimumChildren || sizeOf(node) < minimumChildren)) {
				result[result.length - 1] = node.height == 0
					? leafOf(last.items.concat(node.items), last.itemSummaries.concat(node.itemSummaries))
					: internalOf(last.children.concat(node.children));
			} else {
				result.push(node);
			}
		}
		return result;
	}

	function replaceIn(node:SumTreeNode<T, S>, start:Int, end:Int,
			inserted:Array<T>):Array<SumTreeNode<T, S>> {
		if (node.height == 0) {
			var items = node.items.slice(0, start);
			var summaries = node.itemSummaries.slice(0, start);
			for (item in inserted) {
				items.push(item);
				summaries.push(summarize(item));
			}
			for (index in end...node.items.length) {
				items.push(node.items[index]);
				summaries.push(node.itemSummaries[index]);
			}
			return mergeSmall(chunkLeaves(items, summaries));
		}
		var result:Array<SumTreeNode<T, S>> = [];
		var children = node.children;
		var host = children.length - 1;
		var offset = 0;
		for (index in 0...children.length) {
			if (offset + children[index].count >= start) {
				host = index;
				break;
			}
			offset += children[index].count;
		}
		for (index in 0...children.length) {
			var child = children[index];
			if (index < host) {
				result.push(child);
				continue;
			}
			var childEnd = offset + child.count;
			if (index == host) {
				var localEnd = end.min(childEnd) - offset;
				for (replacement in replaceIn(child, start - offset, localEnd, inserted))
					result.push(replacement);
			} else if (offset < end) {
				var localEnd = end.min(childEnd) - offset;
				for (replacement in replaceIn(child, 0, localEnd, []))
					result.push(replacement);
			} else {
				result.push(child);
			}
			offset = childEnd;
		}
		return group(mergeSmall(result));
	}

	function validateNode(node:SumTreeNode<T, S>, isRoot:Bool):Null<String> {
		var size = sizeOf(node);
		if (size > maximumChildren)
			return "node has more than " + maximumChildren + " entries";
		if (size == 0 && !(isRoot && node.height == 0))
			return "empty node";
		if (isRoot && node.height > 0 && size < 2)
			return "single-child internal root";
		if (node.height == 0) {
			return node.items.length == node.count && node.itemSummaries.length == node.count
				? null : "leaf count mismatch";
		}
		var count = 0;
		for (child in node.children) {
			if (child.height != node.height - 1)
				return "uneven leaf depth";
			var problem = validateNode(child, false);
			if (problem != null)
				return problem;
			count += child.count;
		}
		return count == node.count ? null : "internal count mismatch";
	}

	function refreshIn(node:SumTreeNode<T, S>, index:Int):SumTreeNode<T, S> {
		if (node.height == 0) {
			var summaries = node.itemSummaries.copy();
			summaries[index] = summarize(node.items[index]);
			return leafOf(node.items, summaries);
		}
		var remaining = index;
		var children = node.children.copy();
		for (childIndex in 0...children.length) {
			var child = children[childIndex];
			if (remaining < child.count) {
				children[childIndex] = refreshIn(child, remaining);
				break;
			}
			remaining -= child.count;
		}
		return internalOf(children);
	}

	function collect(node:SumTreeNode<T, S>, offset:Int, start:Int, end:Int, into:Array<T>):Void {
		if (node.height == 0) {
			var first = (start - offset).max(0);
			var last = (end - offset).min(node.items.length);
			for (index in first...last)
				into.push(node.items[index]);
			return;
		}
		var position = offset;
		for (child in node.children) {
			var childEnd = position + child.count;
			if (childEnd > start && position < end)
				collect(child, position, start, end, into);
			position = childEnd;
			if (position >= end)
				break;
		}
	}
}

/** An immutable node inside a `SumTree`. */
class SumTreeNode<T, S> {
	/** 0 for leaves; every leaf in a tree lies at the same depth. */
	public final height:Int;

	/** Leaf items when `height == 0`; empty for internal nodes. */
	public final items:Array<T>;

	/** Cached per-item summaries when `height == 0`; empty for internal nodes. */
	public final itemSummaries:Array<S>;

	/** Child subtrees when `height > 0`; empty for leaves. */
	public final children:Array<SumTreeNode<T, S>>;

	/** Combined summary of every item in this subtree. */
	public final summary:S;

	/** Total number of leaf items in this subtree. */
	public final count:Int;

	/** Creates an immutable `SumTreeNode`. */
	public function new(height:Int, items:Array<T>, itemSummaries:Array<S>,
			children:Array<SumTreeNode<T, S>>, summary:S, count:Int) {
		this.height = height;
		this.items = items;
		this.itemSummaries = itemSummaries;
		this.children = children;
		this.summary = summary;
		this.count = count;
	}
}

/** Result of locating a position inside a `SumTree`. */
class SumTreePosition<T, S> {
	/** Leaf index of the located position, or `tree.length` when past the end. */
	public final index:Int;

	/** The item at `index`, or null when past the end. */
	public final item:Null<T>;

	/** Combined summary of all items strictly before `index`. */
	public final start:S;

	/** Creates a tree position record. */
	public function new(index:Int, item:Null<T>, start:S) {
		this.index = index;
		this.item = item;
		this.start = start;
	}
}

/** A cursor positioned within a `SumTree`: the item, its index, and the summary before it. */
class SumTreeCursor<T, S> {
	/** The item under the cursor, or null past the last item. */
	public private(set) var item:Null<T>;

	/** Leaf index of the cursor, in `0...tree.length`. */
	public private(set) var index:Int;

	/** Combined summary of all items strictly before `index`. */
	public private(set) var start:S;

	/** Creates a cursor over `tree`, positioned past the end until sought. */
	public function new(final tree:SumTree<T, S>) {
		index = 0;
		item = null;
		start = tree.summary();
	}

	/** Moves the cursor to the item selected by `target` in `dimension`. */
	public function seek(dimension:(S) -> Float, target:Float, bias:SeekBias = SeekBias.Right):Void
		place(tree.locate(dimension, target, bias));

	/** Moves the cursor to the leaf at `target`. */
	public function seekIndex(target:Int):Void
		place(tree.locateIndex(target));

	/** Advances to the next item, clamping at `tree.length`. */
	public function next():Void
		seekIndex((index + 1).min(tree.length));

	/** Moves to the previous item, clamping at 0. */
	public function prev():Void
		seekIndex((index - 1).max(0));

	/** Returns items from the cursor up to `target` in `dimension`, leaving the cursor at the target. */
	public function sliceTo(dimension:(S) -> Float, target:Float, bias:SeekBias = SeekBias.Right):Array<T> {
		var from = index;
		seek(dimension, target, bias);
		return tree.slice(from, index.max(from));
	}

	/** Returns every item from the cursor to the end, leaving the cursor past the last item. */
	public function suffix():Array<T> {
		var result = tree.slice(index, tree.length);
		seekIndex(tree.length);
		return result;
	}

	function place(position:SumTreePosition<T, S>):Void {
		index = position.index;
		item = position.item;
		start = position.start;
	}
}

package std.collections;

import std.Comparison;

/**
 * Values taken out least first, in their order (`Comparable`): a binary heap, so adding and taking are O(log n) and the
 * least is seen in O(1). Equal values come out in no particular order. To take the greatest first, give the values a
 * type whose order is reversed.
 */
class PriorityQueue<T:Comparable> {
	final heap:Array<T> = [];

	/** An empty queue. */
	public function new() {}

	/** How many values are held. */
	public var length(get, never):Int;

	inline function get_length():Int
		return heap.length;

	/** Whether no value is held. */
	public function isEmpty():Bool
		return heap.length == 0;

	/** Adds `value`. */
	public function push(value:T):Void {
		heap.push(value);
		var index = heap.length - 1;
		while (index > 0) {
			var parent = (index - 1) >> 1;
			if (Comparison.compare(heap[index], heap[parent]) >= 0)
				break;
			swap(index, parent);
			index = parent;
		}
	}

	/** Removes and answers the least value, or null when empty. */
	public function pop():Null<T> {
		if (heap.length == 0)
			return null;
		var least = heap[0], last = heap.pop();
		if (heap.length > 0) {
			heap[0] = cast last;
			var index = 0;
			while (true) {
				var left = index * 2 + 1, right = left + 1, smallest = index;
				if (left < heap.length && Comparison.compare(heap[left], heap[smallest]) < 0)
					smallest = left;
				if (right < heap.length && Comparison.compare(heap[right], heap[smallest]) < 0)
					smallest = right;
				if (smallest == index)
					break;
				swap(index, smallest);
				index = smallest;
			}
		}
		return least;
	}

	/** The least value, left in the queue, or null when empty. */
	public function peek():Null<T>
		return heap.length == 0 ? null : heap[0];

	/** Removes every value. */
	public function clear():Void
		heap.truncate(0);

	inline function swap(a:Int, b:Int):Void {
		var held = heap[a];
		heap[a] = heap[b];
		heap[b] = held;
	}
}

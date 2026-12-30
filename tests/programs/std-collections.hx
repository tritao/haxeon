import std.collections.Deque;
import std.collections.RingBuffer;
import std.collections.Set;

// std.collections: a set of values kept once by value, a deque that adds and removes at both ends, and a ring buffer
// that keeps the newest values.
struct Point implements Hashable {
	public var x:Int;
	public var y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

function main():Int {
	var numbers = new Set<Int>();
	if (!numbers.add(1) || !numbers.add(2) || numbers.add(1) || numbers.size() != 2 || !numbers.has(2)
		|| numbers.has(3))
		return 1;
	if (!numbers.remove(1) || numbers.remove(1) || numbers.size() != 1 || numbers.isEmpty())
		return 2;
	var words = Set.of(["a", "b", "a", "c"]);
	var total = 0;
	for (word in words)
		total += word.byteLength();
	if (words.size() != 3 || total != 3 || words.values().join("") != "abc")
		return 3;
	var copy = words.copy();
	copy.add("d");
	words.clear();
	if (copy.size() != 4 || !words.isEmpty())
		return 4;
	var points = new Set<Point>();
	points.add(new Point(1, 2));
	if (points.add(new Point(1, 2)) || !points.has(new Point(1, 2)) || points.has(new Point(2, 1)))
		return 5;

	var deque = new Deque<Int>();
	if (deque.popFront() != null || deque.popBack() != null || deque.first() != null || !deque.isEmpty())
		return 6;
	// Past the first ring's eight slots from both ends, so it grows while wrapped.
	for (value in 0...10)
		deque.pushBack(value);
	for (value in 1...6)
		deque.pushFront(-value);
	if (deque.length != 15 || deque.first() != -5 || deque.last() != 9 || deque.get(5) != 0)
		return 7;
	var order = [for (value in deque) value];
	if (order.join(",") != "-5,-4,-3,-2,-1,0,1,2,3,4,5,6,7,8,9")
		return 8;
	if (deque.popFront() != -5 || deque.popBack() != 9 || deque.length != 13)
		return 9;
	var failed = false;
	try
		deque.get(13)
	catch (_:Exception)
		failed = true;
	deque.clear();
	if (!failed || !deque.isEmpty() || deque.popFront() != null)
		return 10;
	return ringBuffer();
}

function throws(action:() -> Void):Bool {
	try
		action()
	catch (_:Exception)
		return true;
	return false;
}

function ringBuffer():Int {
	var ring = new RingBuffer<Int>(4);
	if (ring.capacity != 4 || ring.length != 0 || !ring.isEmpty() || ring.isFull() || ring.first() != null
		|| ring.last() != null || ring.toArray().length != 0 || ring.iterator().hasNext())
		return 11;
	if (!throws(() -> ring.get(0)) || !throws(() -> ring.get(-1)))
		return 12;
	// Partly filled: nothing overwritten yet.
	ring.push(1);
	ring.push(2);
	ring.push(3);
	if (ring.length != 3 || ring.isEmpty() || ring.isFull() || ring.first() != 1 || ring.last() != 3
		|| ring.get(0) != 1 || ring.get(2) != 3 || ring.toArray().join(",") != "1,2,3")
		return 13;
	if (!throws(() -> ring.get(3)))
		return 14;
	ring.push(4);
	if (!ring.isFull() || ring.toArray().join(",") != "1,2,3,4")
		return 15;
	// Wrapped more than once round the ring: only the newest four are kept, oldest first.
	for (value in 5...12)
		ring.push(value);
	if (ring.length != 4 || !ring.isFull() || ring.first() != 8 || ring.last() != 11 || ring.get(1) != 9
		|| ring.toArray().join(",") != "8,9,10,11")
		return 16;
	if (!throws(() -> ring.get(4)) || !throws(() -> ring.get(-1)))
		return 17;
	var walked = [for (value in ring) value];
	if (walked.join(",") != "8,9,10,11")
		return 18;
	ring.clear();
	if (ring.length != 0 || !ring.isEmpty() || ring.first() != null || ring.toArray().length != 0)
		return 19;
	ring.push(1);
	if (ring.toArray().join(",") != "1" || ring.capacity != 4)
		return 20;

	var single = new RingBuffer<String>(1);
	single.push("a");
	if (!single.isFull() || single.first() != "a" || single.last() != "a")
		return 21;
	single.push("b");
	if (single.length != 1 || single.get(0) != "b" || single.toArray().join(",") != "b")
		return 22;
	single.clear();
	if (!single.isEmpty() || single.last() != null)
		return 23;

	if (!throws(() -> new RingBuffer<Int>(0)) || !throws(() -> new RingBuffer<Int>(-3)))
		return 24;
	return 42;
}

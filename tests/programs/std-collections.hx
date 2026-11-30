import std.collections.Deque;
import std.collections.Set;

// std.collections: a set of values kept once by value, and a deque that adds and removes at both ends.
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
		total += word.length;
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
	return failed && deque.isEmpty() && deque.popFront() == null ? 42 : 10;
}

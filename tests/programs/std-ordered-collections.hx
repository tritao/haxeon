import runtime.NumberText;
import std.collections.PriorityQueue;
import std.collections.SortedMap;

// std.collections over Comparable: a map kept in key order with nearest-key lookups, and a queue that takes the least first.
struct Task implements Comparable {
	public var priority:Int;
	public var name:String;

	public function new(priority:Int, name:String) {
		this.priority = priority;
		this.name = name;
	}
}

function main():Int {
	var scores = new SortedMap<String, Int>();
	for (entry in [["carol", "3"], ["alice", "1"], ["bob", "2"], ["dave", "4"]])
		scores.set(entry[0], NumberText.parseIntPrefix(entry[1]) ?? 0);
	scores.set("bob", 20);
	if (scores.size() != 4 || scores.keys().join(",") != "alice,bob,carol,dave" || scores.get("bob") != 20
		|| scores.get("zed") != null || !scores.exists("carol"))
		return 1;
	if (scores.first() != "alice" || scores.last() != "dave" || scores.floor("bz") != "bob"
		|| scores.ceiling("bz") != "carol"
		|| scores.floor("a") != null || scores.ceiling("e") != null || scores.floor("carol") != "carol")
		return 2;
	var joined = [for (name => score in scores) '$name=$score'].join(",");
	if (joined != "alice=1,bob=20,carol=3,dave=4" || [for (name in scores) name].length != 4)
		return 3;
	if (!scores.remove("bob") || scores.remove("bob") || scores.values().join(",") != "1,3,4")
		return 4;
	scores.clear();
	if (!scores.isEmpty() || scores.first() != null)
		return 5;

	var queue = new PriorityQueue<Int>();
	if (queue.pop() != null || queue.peek() != null || !queue.isEmpty())
		return 6;
	for (value in [5, 1, 9, 3, 7, 3, 0, 8])
		queue.push(value);
	if (queue.length != 8 || queue.peek() != 0)
		return 7;
	var order = [];
	while (!queue.isEmpty())
		order.push(queue.pop());
	if (order.join(",") != "0,1,3,3,5,7,8,9")
		return 8;
	var tasks = new PriorityQueue<Task>();
	tasks.push(new Task(2, "write"));
	tasks.push(new Task(1, "plan"));
	tasks.push(new Task(2, "review"));
	var first = tasks.pop(), second = tasks.pop();
	if (first == null || first.name != "plan" || second == null || second.name != "review")
		return 9;
	return 42;
}

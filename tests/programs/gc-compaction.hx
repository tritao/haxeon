import std.memory.Collector;

class Node {
	public final id:Int;
	public var next:Null<Node>;
	public final name:String;
	public final values:Array<Int>;
	public final read:() -> Int;

	public function new(id:Int) {
		this.id = id;
		name = "node " + id;
		values = [id, id + 1, id + 2];
		read = () -> id + values[2];
	}
}

enum Shape {
	Circle(node:Node);
	Pair(left:Node, right:{id:Int, node:Node});
}

/** Keeps one node of every forty made, reached through each kind of reference a program holds. */
class Phase {
	public final nodes:Array<Node> = [];
	public final shapes:Array<Shape> = [];
	public final places:Map<Node, Int> = [];
	public final byName:Map<String, Node> = [];
	public final loose:Array<Dynamic> = [];

	public function new() {
		var last:Null<Node> = null;
		for (index in 0...120000) {
			var node = new Node(index);
			if (index % 40 != 0)
				continue;
			node.next = last;
			last = node;
			places.set(node, nodes.length);
			byName.set(node.name, node);
			shapes.push(index % 80 == 0 ? Circle(node) : Pair(node, {id: index, node: node}));
			loose.push(index % 80 == 0 ? node : node.read);
			nodes.push(node);
		}
	}

	public function intact():Bool {
		for (place in 0...nodes.length) {
			var node = nodes[place], id = place * 40;
			if (node.id != id || node.name != "node " + id || node.values[1] != id + 1 || node.read() != 2 * id + 2)
				return false;
			if (places.get(node) != place || byName.get("node " + id) != node)
				return false;
			if (place > 0 && node.next != nodes[place - 1])
				return false;
			var same = switch shapes[place] {
				case Circle(held): held == node;
				case Pair(left, right): left == node && right.node == node && right.id == id;
			};
			if (!same)
				return false;
		}
		return loose.length == nodes.length;
	}
}

function main():Int {
	if (!Collector.allowMoving())
		return 1;
	for (round in 0...3) {
		var phase = new Phase();
		Collector.collectFully();
		var before = Collector.heapBytes();
		if (!Collector.compact(64 * 1024 * 1024))
			return 2;
		Collector.trim();
		if (Collector.heapBytes() * 2 > before)
			return 3;
		if (!phase.intact())
			return 4;
		// What the survivors moved to and left is allocated from again.
		var after = new Phase();
		if (!phase.intact() || !after.intact())
			return 5;
	}
	return 42;
}

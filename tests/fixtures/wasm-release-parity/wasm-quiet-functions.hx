// A release wasm32 build gives a function that cannot collect no root frame, so a call of it is no safepoint
// (WasmGcRoots.nonCollecting). What its callers hold must survive the collections around it: recursive walks between
// allocations, and a quiet function whose failing check allocates its error while the caller, in a handler, holds
// objects it reads afterwards. Also compiled with a collection on every allocation.

@:hlNative("std", "sys_exit")
extern function exit(code:Int):Void;
class Node {
	public final left:Null<Node>;
	public final right:Null<Node>;
	public final weight:Int;

	public function new(left:Null<Node>, right:Null<Node>, weight:Int) {
		this.left = left;
		this.right = right;
		this.weight = weight;
	}
}

function make(depth:Int):Node
	return depth == 0 ? new Node(null, null, 1) : new Node(make(depth - 1), make(depth - 1), depth);

// Quiet: it only reads and calls itself.
function weigh(node:Null<Node>):Int
	return node == null ? 0 : node.weight + weigh(node.left) + weigh(node.right);

// Quiet and never inlined, being recursive; past the end it raises.
function pick(values:Array<Int>, index:Int, steps:Int):Int
	return steps == 0 ? values[index] : pick(values, index + 1, steps - 1);

// Collects, though it recurses through nothing that does until its last step.
function grow(depth:Int):Node
	return depth == 0 ? make(3) : grow(depth - 1);

function main():Void {
	final values = [3, 5, 7];
	final kept = make(5);
	var total = 0;
	for (round in 0...4) {
		final held = make(4);
		try {
			total += pick(values, 0, round + 1);
		} catch (_:Exception) {
			total += weigh(held);
		}
		final churn = grow(3);
		total += weigh(held) + weigh(churn) + weigh(kept);
	}
	println('quiet $total');
	exit(weigh(kept) == 89 && total > 0 ? 42 : 1);
}

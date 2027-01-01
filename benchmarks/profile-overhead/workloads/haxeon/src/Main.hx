import std.process.Environment;
import std.time.Instant;

// The shared workload of benchmarks/profile-overhead (README.md): the same work, in the same order, in every language.

class Node {
	public final value:Int;
	public final left:Null<Node>;
	public final right:Null<Node>;

	public function new(value:Int, left:Null<Node>, right:Null<Node>) {
		this.value = value;
		this.left = left;
		this.right = right;
	}
}

class Rng {
	var state:Int = 1;

	public function new() {}

	public function next():Int {
		state = (state * 75 + 74) % 65537;
		return state;
	}
}

function build(rng:Rng, depth:Int):Node {
	final value = rng.next();
	return depth == 0 ? new Node(value, null, null) : new Node(value, build(rng, depth - 1), build(rng, depth - 1));
}

function total(node:Node):Int {
	var sum = node.value;
	final left = node.left, right = node.right;
	if (left != null && right != null)
		sum = (sum + total(left) + total(right)) % 1000003;
	return sum;
}

function update(map:Map<Int, Int>, rng:Rng, count:Int, keys:Int):Void
	for (_ in 0...count) {
		final key = rng.next() % keys;
		map[key] = (map[key] ?? 0) + 1;
	}

function lookup(map:Map<Int, Int>, rng:Rng, count:Int, keys:Int, start:Int):Int {
	var checksum = start;
	for (_ in 0...count)
		checksum = (checksum + (map[rng.next() % keys] ?? 0)) % 1000003;
	return checksum;
}

// Alive until the program exits, so a heap profile of live objects has something to show.
var retained:Null<Node> = null;

function main():Void {
	final args = Environment.arguments();
	final rounds = Int.parse(args[0]).unwrap(), depth = Int.parse(args[1]).unwrap();
	final operations = Int.parse(args[2]).unwrap(), keys = Int.parse(args[3]).unwrap();
	final retainedDepth = Int.parse(args[4]).unwrap();
	final started = Instant.now();
	final rng = new Rng();
	final map = new Map<Int, Int>();
	var checksum = 0;
	final kept = build(rng, retainedDepth);
	retained = kept;
	for (_ in 0...rounds) {
		checksum = (checksum * 31 + total(build(rng, depth))) % 1000003;
		update(map, rng, operations, keys);
		checksum = lookup(map, rng, operations, keys, checksum);
	}
	println('checksum=${(checksum + total(kept)) % 1000003}');
	println('work_ms=${started.elapsed() * 1000}');
}

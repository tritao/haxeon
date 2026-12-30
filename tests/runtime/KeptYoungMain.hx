import std.Exception;
import std.memory.Collector;
import std.memory.CollectorPolicy;

private class Node {
	public var next:Null<Node>;
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

/**
 * A process that keeps young collections on (`CollectorPolicy.KeepYoung`), as a compile server does between its
 * requests: what it stores into old blocks after they switch on survives the collections it asks for
 * (tests/integration/test-gc-young-jit.sh).
 */
function main():Void {
	final old = [for (i in 0...4096) new Node(i)];
	println(Collector.setPolicy(KeepYoung) ? "young kept" : "young refused");
	for (round in 0...24) {
		for (node in old)
			node.next = new Node(node.value + round);
		Collector.collect();
		// Takes the blocks a collection that missed one would have freed.
		final _ = [for (_ in 0...4096) new Node(-1)];
		for (node in old) {
			final next = node.next;
			if (next == null || next.value != node.value + round)
				throw new Exception('round $round lost a block');
		}
	}
	println("PASS: kept young collections");
}

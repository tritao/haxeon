import std.fs.Files;
import std.fs.Path;
import std.memory.Collector;
import std.memory.CollectorPolicy;
import std.process.Environment;

private class Node {
	public var next:Null<Node>;
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

/**
 * `Collector.setPolicy` moving between every policy while blocks allocated under one are stored into blocks kept from
 * another: no block is lost, and young collections (counted in `HL_GC_YOUNG_LOG`) run only where the policy, the process
 * (`HL_GC_YOUNG`, `--gc-full-only`) allow them (tests/integration/test-gc-young-jit.sh). The argument says what the
 * process was started to allow: `default`, `static`, `off` or `barred`.
 */
function main():Void {
	final process = Sys.args()[0];
	final young = process == "default" || process == "static";
	final old = [for (i in 0...4096) new Node(i)];
	var round = 0;
	// Runs collections under the policy in force and returns how many of them were young.
	function churn():Int {
		final before = youngCollections();
		for (_ in 0...12) {
			round++;
			for (node in old)
				node.next = new Node(node.value + round);
			Collector.collect();
			// Takes the blocks a collection that missed one would have freed.
			final _ = [for (_ in 0...4096) new Node(-1)];
			for (node in old) {
				final next = node.next;
				if (next == null || next.value != node.value + round)
					throw new haxe.Exception('round $round lost a block');
			}
		}
		return youngCollections() - before;
	}
	function set(policy:CollectorPolicy, followed:Bool):Void {
		if (Collector.setPolicy(policy) != followed)
			throw new haxe.Exception('after round $round: setPolicy($policy) did not return $followed');
	}
	function expect(what:String, ran:Int, wanted:Bool):Void {
		if ((ran > 0) != wanted)
			throw new haxe.Exception('$what ran $ran young collections');
	}

	for (_ in 0...3) {
		set(AutoYoung, process != "off");
		churn();

		set(KeepYoung, young);
		expect("KeepYoung", churn(), young);
		// A preset without concurrent marking leaves the young policy as it is.
		Collector.setMode(Throughput);
		expect("KeepYoung after setMode(Throughput)", churn(), young);
		Collector.setEvacuation(false);

		set(FullOnly, true);
		expect("FullOnly", churn(), false);
		Collector.setMode(Throughput);
		Collector.setEvacuation(false);
		expect("FullOnly after setMode(Throughput)", churn(), false);

		// The code of HL_GC_YOUNG=1 has no barrier for concurrent marking: refused, and the policy stays.
		set(ConcurrentMark, process != "static");
		if (Collector.concurrentMark() != (process != "static"))
			throw new haxe.Exception("concurrent marking is not as ConcurrentMark left it");
		expect("ConcurrentMark", churn(), false);

		set(AutoYoung, process != "off");
		if (Collector.concurrentMark())
			throw new haxe.Exception("AutoYoung left concurrent marking on");
		final ran = churn();
		if (process == "static")
			expect("AutoYoung with HL_GC_YOUNG=1", ran, true);

		// From marking straight to young collections kept on, and back.
		set(ConcurrentMark, process != "static");
		churn();
		set(KeepYoung, young);
		if (Collector.concurrentMark())
			throw new haxe.Exception("KeepYoung left concurrent marking on");
		expect("KeepYoung after ConcurrentMark", churn(), young);
	}
	Sys.println("PASS: every collector policy");
}

function youngCollections():Int {
	final path = Environment.variable("HL_GC_YOUNG_LOG");
	if (path == null)
		throw new haxe.Exception("HL_GC_YOUNG_LOG is not set");
	var count = 0;
	switch Files.readText(Path.of(path)) {
		case Ok(text):
			for (line in text.split("\n"))
				if (line.startsWith("GC-YOUNG,") && line.indexOf(",full=0,") >= 0)
					count++;
		case Err(_):
	}
	return count;
}

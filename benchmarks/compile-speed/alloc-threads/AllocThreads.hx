import runtime.NumberText;
import std.memory.Collector;
import std.process.Environment;
import std.thread.Thread;
import std.time.Clock;

/** A tree node: a small object with pointers, as a compiler's syntax and IR are made of. */
class Node {
	public final left:Null<Node>;
	public final right:Null<Node>;
	public final value:Int;

	public function new(left:Null<Node>, right:Null<Node>, value:Int) {
		this.left = left;
		this.right = right;
		this.value = value;
	}
}

/**
 * How allocation scales across threads (docs/design/PARALLEL_FRONTEND.md). Every thread does the same work, so with perfect scaling
 * the time stays what one thread takes. `compute` allocates nothing and shows what the processor's cores alone give; `allocate`
 * makes garbage; `allocate+live` makes it beside a live heap the collections must mark, as a compile's are.
 */
class AllocThreads {
	static inline final ROUNDS = 40;
	static inline final NODES = 100000;

	static function compute(seed:Int):Int {
		var value = seed | 1;
		for (_ in 0...ROUNDS * NODES * 5) {
			value ^= value << 13;
			value ^= value >>> 17;
			value ^= value << 5;
		}
		return value;
	}

	static function allocate(seed:Int):Int {
		var sum = 0;
		for (_ in 0...ROUNDS) {
			var last:Null<Node> = null;
			for (index in 0...NODES) {
				last = new Node(index & 15 == 0 ? null : last, null, index + seed);
				sum += last.value;
			}
		}
		return sum;
	}

	static function tree(depth:Int):Node
		return new Node(depth == 0 ? null : tree(depth - 1), depth == 0 ? null : tree(depth - 1), depth);

	static function time(threads:Int, @:escaping work:Int->Int):{ms:Float, collections:Int} {
		Collector.collect();
		var before = Collector.collections(), started = Clock.unixTime();
		var running = [for (index in 1...threads) Thread.spawn("alloc", () -> work(index))];
		work(0);
		for (thread in running)
			thread.join();
		return {ms: (Clock.unixTime() - started) * 1000, collections: (Collector.collections() - before).toInt()};
	}

	static function best(name:String, @:escaping work:Int->Int):Void {
		var line = name, one = 0.0;
		for (threads in [1, 2, 4, 6, 8, 12]) {
			var ms = Math.POSITIVE_INFINITY, collections = 0;
			for (_ in 0...5) {
				var run = time(threads, work);
				if (run.ms < ms) {
					ms = run.ms;
					collections = run.collections;
				}
			}
			if (threads == 1)
				one = ms;
			line +=
				'  ${threads}T ${Math.round(ms)}ms x${Math.round(one * threads / ms * 100) / 100} (${collections}gc)';
		}
		println(line);
	}

	static function main():Void {
		// The policy of a one-shot compile (`ProcessMemory.oneShotCompile`), or a collection every so many megabytes: a small number
		// allocates in memory the process has touched before, so what is left is the collector's part and not the kernel's.
		var megabytes = Environment.arguments().length == 0
			? null : NumberText.parseIntPrefix(Environment.arguments()[0]);
		Collector.setMode(Throughput);
		Collector.setHeapTargetBytes(((megabytes == null ? 440.0 * 1024 * 1024 : 0.0)).toInt64());
		Collector.setMinimumTriggerBytes(((megabytes ?? 192) * 1024.0 * 1024).toInt64());
		Collector.setLiveTriggerRatio(0.5);
		best("compute      ", compute);
		best("allocate     ", allocate);
		var live = tree(21);
		best("allocate+live", allocate);
		if (live.value != 21)
			throw new Exception("the live tree was lost");
	}
}

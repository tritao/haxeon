import std.thread.Semaphore;
import std.thread.Thread;
import std.thread.ThreadLocal;

class Counter {
	public var count:Int = 0;

	public function new() {}
}

// Thread-local values: each thread sees only its own, starting unset, and keeps it across calls.
function main():Int {
	var local = new ThreadLocal<Counter>();
	if (local.value != null)
		return 1;
	var mine = new Counter();
	local.value = mine;
	var totals = [0, 0, 0, 0],
		unset = [true, true, true, true],
		done = new Semaphore();
	for (t in 0...4)
		Thread.spawn("worker", () -> {
			unset[t] = local.value == null;
			var counter = new Counter();
			local.value = counter;
			for (_ in 0...10000) {
				var kept = local.value;
				if (kept != null)
					kept.count++;
			}
			totals[t] = counter.count;
			done.release();
		});
	for (_ in 0...4)
		done.acquire();
	for (t in 0...4)
		if (!unset[t] || totals[t] != 10000)
			return 2;
	return local.value == mine && mine.count == 0 ? 42 : 3;
}

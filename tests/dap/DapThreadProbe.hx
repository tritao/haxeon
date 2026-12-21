import std.thread.Thread;

/**
 * A worker thread runs into a breakpoint while the main thread waits for it, after more threads have started than the
 * debugger first has room to trace.
 */
class DapThreadProbe {
	static function work(seed:Int):Int {
		var doubled = seed * 2;
		println("worker");
		return doubled;
	}

	static function main():Void {
		var others = [for (index in 0...8) Thread.spawn("probe.other", () -> index)];
		var worker = Thread.spawn("probe.worker", () -> work(21));
		println(worker.join());
		for (other in others)
			other.join();
	}
}

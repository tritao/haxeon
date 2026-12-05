import std.thread.Thread;

/** A worker thread runs into a breakpoint while the main thread waits for it. */
class DapThreadProbe {
	static function work(seed:Int):Int {
		var doubled = seed * 2;
		Sys.println("worker");
		return doubled;
	}

	static function main():Void {
		var worker = Thread.spawn("probe.worker", () -> work(21));
		Sys.println(worker.join());
	}
}

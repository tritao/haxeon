import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import runtime.NumberText;
import std.process.Environment;
import std.time.Clock;

class ProfilerAllocationBenchmarkMain {
	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 1 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: profiler-allocation-benchmark.hl PORT";
		var session = new ProfilerSession(new DiagnosticsClient("127.0.0.1", port, 5.0));
		for (interval in [0, 1024, 64]) {
			session.reset();
			session.start(100, interval);
			for (_ in 0...15) {
				Clock.sleep(0.1);
				session.poll();
			}
			var stats = session.snapshot().gcStats;
			if (stats.length < 2)
				throw "missing allocation benchmark counters";
			var first = stats[0],
				last = stats[stats.length - 1],
				seconds = last.timestamp - first.timestamp,
				allocations = NumberText.parseFloat(last.allocations) - NumberText.parseFloat(first.allocations);
			println('interval=$interval allocationsPerSecond=${Math.round(allocations / seconds)} sampledSites=${session.snapshot().allocationSamples.length}');
		}
		session.close();
	}
}

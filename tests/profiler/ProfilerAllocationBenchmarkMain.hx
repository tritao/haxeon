import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import runtime.NumberText;
import std.process.Environment;
import std.time.Clock;

class ProfilerAllocationBenchmarkMain {
	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 1 || args.length == 2 ? NumberText.parseIntPrefix(args[0]) : null,
			// Polls of 100 ms each per interval; test-profiler-clients.sh passes a few, to check the benchmark still runs.
			polls = args.length == 2 ? NumberText.parseIntPrefix(args[1]) : 15;
		if (port == null || polls == null || polls <= 0)
			throw "Usage: profiler-allocation-benchmark.hl PORT [POLLS]";
		var session = new ProfilerSession(new DiagnosticsClient("127.0.0.1", port, 5.0));
		for (interval in [0, 1024, 64]) {
			session.reset();
			session.start(100, interval);
			for (_ in 0...polls) {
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

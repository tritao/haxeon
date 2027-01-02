import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import runtime.NumberText;
import std.process.Environment;
import std.time.Instant;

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
			var deadline = Instant.now().after(Math.max(polls * 0.1, 3.0));
			while (Instant.now().isBefore(deadline)) {
				session.poll(1024 * 1024, 0.05);
				var current = session.gcStats.toArray();
				if (current.length >= 2 && current[current.length - 1].timestamp > current[0].timestamp)
					break;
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

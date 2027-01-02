import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import profiler.ProfilerSession.ProfilerSnapshot;
import runtime.NumberText;
import std.process.Environment;
import std.time.Instant;

class ProfilerAllocationMain {
	static function hasNativeLocation(snapshot:ProfilerSnapshot):Bool {
		for (stack in snapshot.stacks)
			for (frame in stack.frameDetails)
				if (frame.nativeModule != null && frame.nativeOffset != null)
					return true;
		return false;
	}

	static function hasRequiredTelemetry(session:ProfilerSession, snapshot:ProfilerSnapshot):Bool {
		var values = snapshot.gcStats;
		if (snapshot.timelineSamples.length == 0)
			return false;
		if (snapshot.allocationSamples.length == 0 || snapshot.allocationSamples[0].frameDetails.length == 0)
			return false;
		if (values.length < 2)
			return false;
		var first = values[0], last = values[values.length - 1];
		if (NumberText.parseFloat(last.allocated) <= NumberText.parseFloat(first.allocated)
			|| NumberText.parseFloat(last.allocations) <= NumberText.parseFloat(first.allocations))
			return false;
		return session.nativeSymbolCount() > 0 && hasNativeLocation(snapshot);
	}

	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 1 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: profiler-allocation-test.hl PORT";
		var session = new ProfilerSession(new DiagnosticsClient("127.0.0.1", port, 5.0));
		session.start(100, 1024);
		var deadline = Instant.now().after(9.0),
			snapshot = session.snapshot();
		while (Instant.now().isBefore(deadline) && !hasRequiredTelemetry(session, snapshot)) {
			session.poll(1024 * 1024, 0.05);
			snapshot = session.snapshot();
		}
		var values = snapshot.gcStats;
		if (snapshot.timelineSamples.length == 0)
			throw "missing time-correlated stack samples";
		if (snapshot.allocationSamples.length == 0 || snapshot.allocationSamples[0].frameDetails.length == 0)
			throw "missing allocation-site stack samples";
		if (values.length < 2)
			throw "missing GC counter timeline";
		var first = values[0], last = values[values.length - 1];
		if (NumberText.parseFloat(last.allocated) <= NumberText.parseFloat(first.allocated)
			|| NumberText.parseFloat(last.allocations) <= NumberText.parseFloat(first.allocations))
			throw "allocation counters did not increase";
		if (session.nativeSymbolCount() == 0)
			throw "missing native symbol metadata";
		if (!hasNativeLocation(snapshot))
			throw "missing native module/offset attribution";
		session.close();
		println('PASS: allocation and GC counters increased; nativeSymbols=${session.nativeSymbolCount()}');
	}
}

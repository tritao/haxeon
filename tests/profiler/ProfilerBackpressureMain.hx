import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import runtime.NumberText;
import std.process.Environment;
import std.time.Clock;

class ProfilerBackpressureMain {
	static function require(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 1 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: profiler-backpressure-test.hl PORT";
		var session = new ProfilerSession(new DiagnosticsClient("127.0.0.1", port, 15.0));
		try {
			session.start(250);
			// Deliberately stop consuming long enough to put pressure on the runtime's buffer pool.
			Clock.sleep(8.0);
			for (_ in 0...24) {
				session.poll(64 * 1024);
				Clock.sleep(0.05);
			}
			var snapshot = session.snapshot();
			require(snapshot.bufferCapacity > 0, "missing buffer capacity");
			require(snapshot.bufferUsed >= 0 && snapshot.bufferUsed <= snapshot.bufferCapacity,
				"profiler buffer was not bounded");
			require(snapshot.requestedSampleRate == 250, "requested sampling rate changed");
			var sawRevision2 = false;
			for (revision in snapshot.metadataRevisions)
				if (revision == 2)
					sawRevision2 = true;
			require(sawRevision2, "metadata did not follow hot reload under pressure");
			require(snapshot.unresolvedFrames == 0,
				'slow transport produced ${snapshot.unresolvedFrames} unresolved frames in ${snapshot.samples} samples');
			println('PASS: bounded profiler pressure=${snapshot.bufferUtilization} stalls=${snapshot.stalls} sampled=${snapshot.sampleRecords}');
		} catch (error:Dynamic) {
			session.close();
			throw error;
		}
		session.close();
	}
}

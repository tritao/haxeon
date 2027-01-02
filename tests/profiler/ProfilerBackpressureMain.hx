import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import runtime.NumberText;
import std.process.Environment;
import std.time.Clock;
import std.time.Instant;

class ProfilerBackpressureMain {
	static function require(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function assertBoundedBuffer(snapshot:ProfilerSnapshot):Void {
		require(snapshot.bufferCapacity > 0, "missing buffer capacity");
		require(snapshot.bufferUsed >= 0 && snapshot.bufferUsed <= snapshot.bufferCapacity,
			"profiler buffer was not bounded");
	}

	static function hasRevision(snapshot:ProfilerSnapshot, expected:Int):Bool {
		for (revision in snapshot.metadataRevisions)
			if (revision == expected)
				return true;
		return false;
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
			// Drain incrementally until hot-reload revision 2 metadata arrives (or the bounded deadline expires),
			// verifying buffer bounds throughout the drain rather than assuming a fixed small poll count.
			var deadline = Instant.now().after(20.0),
				sawRevision2 = false,
				snapshot = session.snapshot();
			while (Instant.now().isBefore(deadline)) {
				session.poll(64 * 1024, 0.05);
				snapshot = session.snapshot();
				assertBoundedBuffer(snapshot);
				if (hasRevision(snapshot, 2)) {
					sawRevision2 = true;
					break;
				}
			}
			if (sawRevision2) {
				// Drain any immediately queued post-reload frames to verify their symbol resolution too.
				session.poll(256 * 1024, 0.0);
				snapshot = session.snapshot();
			}
			assertBoundedBuffer(snapshot);
			require(snapshot.requestedSampleRate == 250, "requested sampling rate changed");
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

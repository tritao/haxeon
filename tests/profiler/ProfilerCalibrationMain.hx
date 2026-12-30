import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import runtime.NumberText;
import std.process.Environment;
import std.time.Clock;

class ProfilerCalibrationMain {
	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 1 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: profiler-calibration-test.hl PORT";
		var session = new ProfilerSession(new DiagnosticsClient("127.0.0.1", port, 5.0));
		for (rate in [100, 250, 1000]) {
			session.start(rate);
			var before = session.sampleRecords;
			for (_ in 0...10) {
				Clock.sleep(0.1);
				session.poll();
			}
			session.pause();
			var snapshot = session.snapshot();
			if (snapshot.sampleRecords <= before || snapshot.generatedBytes <= 0)
				throw 'missing calibration telemetry at $rate Hz';
			println('rate=$rate samples=${snapshot.sampleRecords - before} bytes=${snapshot.generatedBytes} stalls=${snapshot.stalls}');
		}
		session.close();
		println("PASS: profiler sample volume calibrated at 100, 250, and 1000 Hz");
	}
}

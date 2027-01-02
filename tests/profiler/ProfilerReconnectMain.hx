import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import runtime.NumberText;
import std.process.Environment;
import std.time.Clock;
import std.time.Instant;

class ProfilerReconnectMain {
	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 2 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: profiler-reconnect-test.hl PORT TOKEN";
		var first = connect(port, args[1]),
			sawDisconnect = false,
			disconnectDeadline = Instant.now().after(10.0);
		while (!sawDisconnect && Instant.now().isBefore(disconnectDeadline)) {
			try
				first.poll(1024 * 1024, 0.05)
			catch (_:Dynamic)
				sawDisconnect = true;
		}
		first.close();
		if (!sawDisconnect)
			throw "profiler did not observe runtime disconnect";
		var delay = 0.1, deadline = Instant.now().after(10.0), second:Null<ProfilerSession> = null;
		while (second == null && Instant.now().isBefore(deadline)) {
			try
				second = connect(port, args[1])
			catch (_:Dynamic) {
				Clock.sleep(delay);
				delay = Math.min(1.0, delay * 2);
			}
		}
		if (second == null)
			throw "profiler did not reconnect after runtime restart";
		var sampleDeadline = Instant.now().after(5.0);
		while (second.samples == 0 && Instant.now().isBefore(sampleDeadline))
			second.poll(1024 * 1024, 0.05);
		if (second.snapshot().samples == 0) {
			second.close();
			throw "reconnected profiler produced no samples";
		}
		second.close();
		println("PASS: profiler reconnects after runtime restart with bounded backoff");
	}

	static function connect(port:Int, token:String):ProfilerSession {
		var session = new ProfilerSession(new DiagnosticsClient("127.0.0.1", port, 1.0, token));
		session.start(100);
		return session;
	}
}

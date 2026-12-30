import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import runtime.NumberText;
import std.process.Environment;
import std.time.Clock;

class ProfilerReconnectMain {
	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 2 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: profiler-reconnect-test.hl PORT TOKEN";
		var first = connect(port, args[1]), sawDisconnect = false;
		while (!sawDisconnect) {
			try {
				Clock.sleep(0.05);
				first.poll();
			} catch (_:Dynamic)
				sawDisconnect = true;
		}
		first.close();
		var delay = 0.1, deadline = Clock.unixTime() + 10.0, second:Null<ProfilerSession> = null;
		while (second == null && Clock.unixTime() < deadline) {
			try
				second = connect(port, args[1])
			catch (_:Dynamic) {
				Clock.sleep(delay);
				delay = Math.min(1.0, delay * 2);
			}
		}
		if (second == null)
			throw "profiler did not reconnect after runtime restart";
		Clock.sleep(0.1);
		second.poll();
		if (second.snapshot().samples == 0)
			throw "reconnected profiler produced no samples";
		second.close();
		println("PASS: profiler reconnects after runtime restart with bounded backoff");
	}

	static function connect(port:Int, token:String):ProfilerSession {
		var session = new ProfilerSession(new DiagnosticsClient("127.0.0.1", port, 1.0, token));
		session.start(100);
		return session;
	}
}

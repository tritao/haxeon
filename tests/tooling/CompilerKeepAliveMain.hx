import build.BuildSession;
import driver.NamedMains;
import platform.Console;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;
import std.thread.Thread;
import std.time.Clock;

/**
 * A watch session keeps its compiler worker however long it pauses: its keepalive pings count as activity. Once the
 * session stops pinging (it ended or died), the worker still exits within its idle timeout, as an unused one does.
 */
@:access(cli.CompilerServer)
class CompilerKeepAliveMain {
	static final IDLE_SECONDS = 1;

	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_COMPILER_IDLE_SECONDS"]);
		Environment.setVariable("HAXEON_COMPILER_IDLE_SECONDS", ValueText.of(IDLE_SECONDS));
		var root = HostFiles.fullPath(".") + "/out/compiler-keepalive-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);

		// Without a session the worker idles out.
		var unused = root + "/unused.json";
		start(unused);
		expect(exitsWithin(unused, IDLE_SECONDS + 2), "a worker nobody pings must exit after its idle timeout");

		// A session pausing for three idle timeouts keeps its worker.
		var kept = root + "/kept.json", session = new BuildSession();
		start(kept);
		session.workerPings.set(kept, 0);
		var pauseEnd = Clock.unixTime() + IDLE_SECONDS * 3;
		while (Clock.unixTime() < pauseEnd) {
			session.keepWorkersAlive();
			Clock.sleep(0.05);
		}
		expect(HostFiles.exists(kept), "a worker the session pings must not idle out during a long pause");
		expect(session.workerPings.exists(kept), "the session must still know its worker");

		// The session ends: no more pings, and the worker exits within a bounded time.
		expect(exitsWithin(kept, IDLE_SECONDS + 2), "a worker must exit after its session stops pinging");

		// A gone worker is forgotten, so the session does not keep trying it.
		session.keepWorkersAlive();
		expect(!session.workerPings.exists(kept), "a session must forget a worker that is gone");
		println("compiler keepalive passed");
		restore();
	}

	static function start(statePath:String):Void {
		Thread.spawn("test", () -> cli.CompilerServer.serve(statePath));
		var deadline = Clock.unixTime() + 30;
		while (!HostFiles.exists(statePath) && Clock.unixTime() < deadline)
			Clock.sleep(0.01);
		expect(HostFiles.exists(statePath), "the worker must publish its state file");
	}

	/** The worker removes its state file as it exits. */
	static function exitsWithin(statePath:String, seconds:Float):Bool {
		var deadline = Clock.unixTime() + seconds;
		while (HostFiles.exists(statePath) && Clock.unixTime() < deadline)
			Clock.sleep(0.05);
		return !HostFiles.exists(statePath);
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition) {
			Console.writeError(message + "\n");
			Environment.exit(1);
		}
	}
}

import cli.CompilerServer;
import compiler.core.DynamicJson;
import compiler.protocol.CompilerServerProtocol;
import compiler.protocol.CompilerServerResponses;
import platform.Console;
import platform.HostFiles;
import runtime.SystemRandom;
import std.net.TcpStream;
import std.process.Environment;
import std.thread.Thread;
import std.time.Clock;

/**
 * A compile error in a live session keeps the session's history: a typo saved right after a good edit, then its fix, patches
 * the module the host runs, with the same identity, without the history the server records once it is idle.
 */
class LiveCompileRecoveryMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/live-compile-recovery-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var statePath = root + "/server.json", main = root + "/Main.hx", output = root + "/live.hl";
		Thread.spawn("test", () -> CompilerServer.serve(statePath));
		var deadline = Clock.unixTime() + 30;
		while (!HostFiles.exists(statePath) && Clock.unixTime() < deadline)
			Clock.sleep(0.01);
		expect(HostFiles.exists(statePath), "the server must publish its state file");
		var server = CompilerServerProtocol.decodeState(HostFiles.readText(statePath));
		expect(server != null, "the server's state must be readable");
		function request(value:CompilerServerRequest):Int {
			var socket = TcpStream.connectTo("127.0.0.1", Needed.present(server, "server").port).unwrap();
			CompilerServerProtocol.writeRequest(socket, Needed.present(server, "server").token, value);
			var status = -1;
			var responses = new CompilerServerResponses(socket);
			while (status < 0)
				switch responses.next() {
					case Status(code):
						status = code;
					case Message(_) | Diagnostics(_) | FileDiagnostics(_, _) | QueryAnswer(_):
				}
			_ = socket.close();
			return status;
		}
		function build(body:String):Int {
			HostFiles.writeText(main,
				'class Main {
				@:keep public static function tick():Int return $body;
				public static function main():Void {}
			}');
			return request(Compile([
				"--target=hl",
				"--entry=Main",
				"--root=" + root,
				"--live",
				"--output=" + output,
				main
			]));
		}
		expect(build("1") == 0 && build("2") == 0, "the good edits must compile");
		var published:Dynamic = DynamicJson.parse(HostFiles.readText(output + ".live.json"));
		expect(published.patchAvailable == true, "the good edit must publish a patch");
		expect(build("typo") != 0, "the typo must fail compilation");
		expect(HostFiles.readText(output + ".live.stamp") == published.moduleIdentity + ":" + published.revision,
			"the typo must leave the good edit published");
		expect(build("3") == 0, "the fixed edit must compile");
		expect(!HostFiles.exists(output + ".live.state"), "recovery must use the history still in the server");
		var fixed:Dynamic = DynamicJson.parse(HostFiles.readText(output + ".live.json"));
		expect(fixed.moduleIdentity == published.moduleIdentity && fixed.baseRevision == published.revision
			&& fixed.patchAvailable == true && fixed.requiresReload == false,
			"the fixed edit must patch the last good publication");
		request(Shutdown);
		deadline = Clock.unixTime() + 30;
		while (HostFiles.exists(statePath) && Clock.unixTime() < deadline)
			Clock.sleep(0.01);
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: a fixed edit patches the last good live publication");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition) {
			Console.writeError("FAIL: " + message + "\n");
			Environment.exit(1);
		}
	}
}

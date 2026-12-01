import build.CompilerSources;
import build.HashLinkPath;
import build.HaxeonSdk;
import build.execution.CompilerClient;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

/**
 * The compiler worker on Windows: how the CLI starts it (`CompilerClient.startWindowsWorker`) and the program it runs
 * (`CompilerClient.ensureArtifact`). tests/integration/test-windows-worker-start.ps1 builds this main with the self-hosted
 * compiler and with the pinned Haxe, and runs each build.
 *
 *   start SDK DIRECTORY PROGRAM    the start returns while the worker runs on, and the pipe a caller reads the CLI's output
 *                                  from closes when the CLI exits, not when the worker does (PROGRAM is this main's bytecode)
 *   cli SDK LOG                    the helper `start` runs as the CLI: it starts a worker that writes to LOG for 14 s, and exits
 *   artifact SDK DIRECTORY STAMP   the worker program for the SDK's sources is built, or copied from the one the native build
 *                                  prebuilt, and serves; STAMP, which cmake/haxeon-compiler-server.cmake wrote, is the stamp the
 *                                  CLI expects of a prebuilt worker
 */
@:access(build.execution.CompilerClient)
class WindowsWorkerStartMain {
	static function main():Void {
		var arguments = Sys.args();
		switch arguments.length == 0 ? "" : arguments[0] {
			case "start" if (arguments.length == 4):
				start(arguments[1], arguments[2], arguments[3]);
			case "cli" if (arguments.length == 3):
				cli(arguments[1], arguments[2]);
			case "artifact" if (arguments.length == 4):
				artifact(arguments[1], arguments[2], arguments[3]);
			case _:
				fail("Usage: start SDK DIRECTORY PROGRAM | cli SDK LOG | artifact SDK DIRECTORY STAMP");
		}
	}

	static function start(sdk:String, directory:String, program:String):Void {
		var log = Path.join([directory, "worker.log"]), began = Sys.time();
		var process = new Process(HashLinkPath.executable(sdk), [program, "cli", sdk, log]);
		// Returns at the end of the CLI's output: when the last process holding the pipe's write end lets go of it.
		var output = process.stdout.readAll().toString(), ended = Sys.time() - began;
		var status = process.exitCode();
		process.close();
		expect(status == 0 && output.indexOf("started 0") >= 0, 'the CLI could not start the worker (exit $status): $output');
		expect(ended < 8, 'the CLI\'s output ended ${Math.round(ended)} s after it started, when its worker exited, not when it did');
		var size = fileSize(log);
		Sys.sleep(2.5);
		expect(fileSize(log) > size, "the worker must keep running after the CLI exited");
		// The worker (ping) exits on its own; the test waits for it so that it leaves nothing running.
		var deadline = Sys.time() + 30, last = -1.0;
		while (Sys.time() < deadline && fileSize(log) != last) {
			last = fileSize(log);
			Sys.sleep(2.5);
		}
		Sys.println('PASS: the worker start returned and the CLI\'s output ended after ${Math.round(ended * 10) / 10} s while '
			+ "the worker ran on");
	}

	static function cli(sdk:String, log:String):Void {
		var ping = Path.join([Sys.getEnv("SystemRoot"), "System32", "PING.EXE"]), began = Sys.time();
		var status = CompilerClient.startWindowsWorker(sdk, [ping, "-n", "15", "127.0.0.1"], log);
		Sys.println('started $status after ${Math.round((Sys.time() - began) * 1000)} ms');
	}

	static function artifact(sdk:String, directory:String, stampFile:String):Void {
		var source = Path.join([HaxeonSdk.source(sdk), "src"]), expected = CompilerSources.workerStamp(sdk, source),
			written = File.getContent(stampFile);
		expect(written == expected, 'cmake/haxeon-compiler-server.cmake wrote the stamp\n$written\nwhere the CLI expects\n$expected');
		var prebuilt = CompilerSources.prebuiltWorker(sdk, source), program = Path.join([directory, "worker.hl"]),
			began = Sys.time();
		CompilerClient.ensureArtifact(source, program, sdk, CompilerSources.WORKER_MAIN);
		expect(FileSystem.exists(program), "no worker program was built");
		if (prebuilt != null)
			expect(File.getBytes(prebuilt).compare(File.getBytes(program)) == 0, "the copied worker differs from the prebuilt one");
		var how = prebuilt != null ? "copied the prebuilt worker" : "built the worker", took = Math.round(Sys.time() - began);
		// Should the retire request fail, the worker still exits soon.
		Sys.putEnv("HAXEON_COMPILER_IDLE_SECONDS", "30");
		var state = Path.join([directory, "worker.json"]);
		expect(CompilerClient.startWindowsWorker(sdk, [HashLinkPath.executable(sdk), program, state],
			Path.join([directory, "worker-serve.log"])) == 0, "the worker program could not be started");
		var deadline = Sys.time() + 60, connection = CompilerClient.connect(state);
		while (connection == null && Sys.time() < deadline) {
			Sys.sleep(0.1);
			connection = CompilerClient.connect(state);
		}
		if (connection == null) {
			fail("the worker never served; see " + Path.join([directory, "worker-serve.log"]));
			return;
		}
		connection.socket.close();
		expect(CompilerClient.requestRetirement(state), "the worker did not retire on request");
		Sys.println('PASS: $how in $took s, and it served');
	}

	static function fileSize(path:String):Float
		return FileSystem.exists(path) ? FileSystem.stat(path).size : 0;

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			fail(message);

	static function fail(message:String):Void {
		Sys.stderr().writeString('FAIL: $message\n');
		Sys.exit(1);
	}
}

import build.CompilerSources;
import build.HashLinkPath;
import build.execution.AtomicFile;
import build.execution.CompilerClient;
import haxe.io.Path;
import project.Sdk;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

/**
 * The compiler worker on Windows: how the CLI starts it (`CompilerClient.startWindowsWorker`) and the program it runs
 * (`CompilerClient.ensureArtifact`). tests/integration/test-windows-worker-start.ps1 builds this main with the self-hosted
 * compiler and runs it.
 *
 *   start SDK DIRECTORY PROGRAM    the start returns while the worker runs on, and the pipe a caller reads the CLI's output
 *                                  from closes when the CLI exits, not when the worker does (PROGRAM is this main's bytecode)
 *   cli SDK LOG                    the helper `start` runs as the CLI: it starts a worker that writes to LOG for 14 s, and exits
 *   artifact SDK DIRECTORY STAMP   the worker program for the SDK's sources is built, or copied from the one the native build
 *                                  prebuilt, and serves; STAMP, which cmake/haxeon-compiler-server.cmake wrote, is the stamp the
 *                                  CLI expects of a prebuilt worker
 *   publish DIRECTORY              publishing a program (`AtomicFile.replaceFile`, as the client does) waits while another
 *                                  program holds the staged file open without sharing its deletion, as Defender does a file
 *                                  just written, and then moves it into place
 */
@:access(build.execution.CompilerClient)
class WindowsWorkerStartMain {
	static function main():Void {
		var savedIdle = Sys.getEnv("HAXEON_COMPILER_IDLE_SECONDS");
		var arguments = Sys.args();
		function restoreIdle():Void {
			var value = savedIdle;
			if (value == null)
				std.process.Environment.removeVariable("HAXEON_COMPILER_IDLE_SECONDS");
			else
				Sys.putEnv("HAXEON_COMPILER_IDLE_SECONDS", value);
		}
		try {
			switch arguments.length == 0 ? "" : arguments[0] {
				case "start" if (arguments.length == 4):
					start(arguments[1], arguments[2], arguments[3]);
				case "cli" if (arguments.length == 3):
					cli(arguments[1], arguments[2]);
				case "artifact" if (arguments.length == 4):
					artifact(arguments[1], arguments[2], arguments[3]);
				case "publish" if (arguments.length == 2):
					publish(arguments[1]);
				case _:
					fail("Usage: start SDK DIRECTORY PROGRAM | cli SDK LOG | artifact SDK DIRECTORY STAMP | publish DIRECTORY");
			}
			restoreIdle();
		} catch (error:Dynamic) {
			restoreIdle();
			throw error;
		}
	}

	static function start(sdk:String, directory:String, program:String):Void {
		var log = Path.join([directory, "worker.log"]), began = Sys.time();
		var process = new Process(HashLinkPath.executable(sdk), [program, "cli", sdk, log]);
		// Returns at the end of the CLI's output: when the last process holding the pipe's write end lets go of it.
		var output = process.stdout.readAll().toString(), ended = Sys.time() - began;
		var status = process.exitCode();
		process.close();
		expect(status == 0 && output.contains("started 0"),
			'the CLI could not start the worker (exit $status): $output');
		expect(ended < 8,
			'the CLI\'s output ended ${Math.round(ended)} s after it started, when its worker exited, not when it did');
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
		var systemRoot = Sys.getEnv("SystemRoot") ?? "C:\\Windows";
		var ping = Path.join([systemRoot, "System32", "PING.EXE"]), began = Sys.time();
		var status = CompilerClient.startWindowsWorker(sdk, [ping, "-n", "15", "127.0.0.1"], log);
		Sys.println('started $status after ${Math.round((Sys.time() - began) * 1000)} ms');
	}

	static function artifact(sdk:String, directory:String, stampFile:String):Void {
		var sdkSource = Sdk.source(sdk);
		if (sdkSource == null)
			throw new haxe.Exception('SDK $sdk has no source directory');
		var source = Path.join([sdkSource, "src"]),
			expected = CompilerSources.workerStamp(sdk, source),
			written = File.getContent(stampFile);
		expect(written == expected,
			'cmake/haxeon-compiler-server.cmake wrote the stamp\n$written\nwhere the CLI expects\n$expected');
		var prebuilt = CompilerSources.prebuiltWorker(sdk, source),
			program = Path.join([directory, "worker.hl"]),
			began = Sys.time();
		CompilerClient.ensureArtifact(source, program, sdk, CompilerSources.WORKER_MAIN);
		expect(FileSystem.exists(program), "no worker program was built");
		if (prebuilt != null)
			expect(File.getBytes(prebuilt).compare(File.getBytes(program)) == 0,
				"the copied worker differs from the prebuilt one");
		var how = prebuilt != null ? "copied the prebuilt worker" : "built the worker",
			took = Math.round(Sys.time() - began);
		Sys.println('artifact: $how in $took s; starting worker');
		// Should the retire request fail, the worker still exits soon.
		Sys.putEnv("HAXEON_COMPILER_IDLE_SECONDS", "30");
		var state = Path.join([directory, "worker.json"]);
		expect(CompilerClient.startWindowsWorker(sdk, [HashLinkPath.executable(sdk), program, state],
			Path.join([directory, "worker-serve.log"])) == 0, "the worker program could not be started");
		Sys.println("artifact: worker started; connecting");
		var deadline = Sys.time() + 60, connection = CompilerClient.connect(state);
		while (connection == null && Sys.time() < deadline) {
			Sys.sleep(0.1);
			connection = CompilerClient.connect(state);
		}
		if (connection == null) {
			fail("the worker never served; see " + Path.join([directory, "worker-serve.log"]));
			return;
		}
		// Send a Ping so the worker records hadClient = true and accepts an immediate Retire request.
		try {
			compiler.driver.CompilerServerProtocol.writeRequest(connection.socket, connection.token, Ping);
			connection.socket.setReadTimeout(5).unwrap();
			new compiler.driver.CompilerServerResponses(connection.socket).next();
		} catch (_:haxe.Exception) {}
		_ = connection.socket.close();
		Sys.println("artifact: connected; retiring worker");
		expect(CompilerClient.requestRetirement(state, 5) == true, "the worker did not retire on request");
		Sys.println('PASS: $how in $took s, and it served');
	}

	static function publish(directory:String):Void {
		var built = Path.join([directory, "staged.hl"]),
			artifact = Path.join([directory, "published.hl"]),
			ready = Path.join([directory, "held"]);
		File.saveContent(built, "program");
		// PowerShell opens the file sharing only reads, so a rename (which needs delete access) fails until it lets go.
		var script = "$f = [IO.File]::Open('" + built + "', 'Open', 'Read', 'Read'); [IO.File]::WriteAllText('" + ready
			+ "', ''); Start-Sleep -Milliseconds 500; $f.Close()";
		var holder = new Process("powershell", ["-NoProfile", "-NonInteractive", "-Command", script]);
		var deadline = Sys.time() + 30;
		while (!FileSystem.exists(ready) && Sys.time() < deadline)
			Sys.sleep(0.02);
		expect(FileSystem.exists(ready), "the helper never opened the staged file");
		var held = false;
		try
			FileSystem.rename(built, artifact)
		catch (_:haxe.Exception)
			held = true;
		expect(held, "a rename succeeded while the helper held the file, so this test shows nothing");
		var began = Sys.time();
		AtomicFile.replaceFile(built, artifact, CompilerClient.PUBLISH_RETRY_SECONDS * 2);
		var waited = Sys.time() - began;
		holder.exitCode();
		holder.close();
		expect(FileSystem.exists(artifact) && File.getContent(artifact) == "program", "the program was not published");
		expect(!FileSystem.exists(built), "the staged file is still there");
		Sys.println('PASS: publishing waited ${Math.round(waited * 10) / 10} s for the file to be let go, then moved it');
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

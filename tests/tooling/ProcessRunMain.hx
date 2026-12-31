import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.ffi.ProcessOutputCapture;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.ProcessStatus;
import runtime.SystemRandom;
import runtime.ValueText;
import std.Exception;
import std.process.Environment;
import std.time.Clock;

/**
 * `ProcessStatus.run`, which the CLI starts its children with (the CLI's bytecode while the executable built ahead of time is
 * stale, the compiler's roles, the batches of `haxeon dev format`): every argument reaches the program as given, with no shell
 * to quote for, and more of them than one shell command line holds (128 KB on Linux, where joining them into `/bin/sh -c`
 * failed with exit 127) still run. The exit code is the program's, and a program that is not there is 127.
 */
class ProcessRunMain {
	static function main():Void {
		if (HostSystem.systemName() == "Windows") {
			println("SKIP: the cases run /bin/sh");
			return;
		}
		var awkward = ["a b", "it's", "\"quoted\"", "$HOME", "`id`", "; exit 9", "back\\slash", "", "*", "line\nbreak"];
		// The program writes back each argument it got, ended by \x01 (a HashLink string may not hold NUL).
		var written = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			'haxeon-process-run-${SystemRandom.next(1000000)}'
		]);
		expect(ProcessStatus.run("/bin/sh", ["-c", 'printf "%s\\001" "$$@" > "$$0"', written].concat(awkward)), 0,
			"arguments that a shell would reread");
		var echoed = HostFiles.readText(written).split("\x01");
		HostFiles.deleteFile(written);
		echoed.pop();
		if (echoed.join("|") != awkward.join("|") || echoed.length != awkward.length)
			throw new Exception('the arguments arrived as ${echoed.map(item -> '[$item]').join(" ")}');
		// 4000 arguments of 64 characters: 256 KB, twice what one shell command line may hold.
		var many = [for (index in 0...4000) ValueText.of(index).padStart(64, "0")];
		expect(ProcessStatus.run("/bin/sh",
			["-c", '[ $$# -eq 4000 ] && [ "$${4000}" = "${many[3999]}" ]', "sh"].concat(many)), 0,
			"256 KB of arguments");
		expect(ProcessStatus.run("/bin/sh", ["-c", "exit 7"]), 7, "an exit code");
		expect(ProcessStatus.run("/nonexistent/haxeon-process-run", []), 127, "a program that is not there");
		println("PASS: ProcessStatus.run passes each argument as given, 256 KB of them too, and returns the exit code");
		fullPipes();
		heldPipes();
		endless();
	}

	/** A child that never pauses still ends at the limit, and one a signal ends is reported as a shell reports it. */
	static function endless():Void {
		var captured = ProcessRunner.captureBytes("yes", [], null, 1);
		expect(captured.status, 124, "a child that never stops writing");
		if (captured.stdout.length == 0)
			throw new Exception("what an endless child wrote was lost");
		expect(ProcessRunner.captureBytes("/bin/sh", ["-c", "kill -TERM $$"], null, 30).status, 143,
			"a child a signal ended");
		println("PASS: a capture's limit holds against endless output, and a signal is 128 plus its number");
	}

	/** Each stream gets far more than a pipe holds, standard error first, so reading one before the other would not end. */
	static function fullPipes():Void {
		var flood = [
			"-c",
			"head -c 300000 /dev/zero | tr '\\0' e >&2; head -c 300000 /dev/zero | tr '\\0' o"
		];
		var captured = ProcessRunner.captureBytes("/bin/sh", flood, null, 30);
		expect(captured.status, 0, "a child that fills both pipes");
		expect(captured.stdout.length, 300000, "bytes of standard output");
		expect(captured.stderr.length, 300000, "bytes of standard error");
		var limited = ProcessOutputCapture.capture("/bin/sh", flood, 4096, 30);
		expect(limited.stdout.byteLength(), 300000, "bytes of standard output beside a capped standard error");
		expect(limited.stderr.byteLength(), 4096, "bytes kept of a capped standard error");
		expect(limited.stderrTruncated ? 1 : 0, 1, "a capped standard error is marked");
		println("PASS: captures drain a full standard error beside a full standard output");
	}

	/** The shell is killed at the limit, but the `sleep` it started keeps both pipes open long after. */
	static function heldPipes():Void {
		var held = ["-c", "sleep 30 & echo started; echo warned >&2; wait"];
		var began = Clock.unixTime();
		var captured = ProcessRunner.captureBytes("/bin/sh", held, null, 1);
		expect(captured.status, 124, "a timed-out child whose pipes stay open");
		if (captured.stdout.toString() != "started\n" || captured.stderr.toString() != "warned\n")
			throw new Exception("what a timed-out child wrote was lost");
		var message = "";
		try
			ProcessOutputCapture.capture("/bin/sh", held, null, 1)
		catch (error:InternalError)
			message = error.message;
		if (!message.contains("timed out"))
			throw new Exception('a timed-out capture answered "$message"');
		// One second of limit and two of draining, each.
		var elapsed = Clock.unixTime() - began;
		if (elapsed > 15)
			throw new Exception('timed-out captures took ${Math.round(elapsed)}s: they waited for the pipes to close');
		println("PASS: a timeout holds while a process the child started keeps its pipes open");
	}

	static function expect(actual:Int, expected:Int, what:String):Void
		if (actual != expected)
			throw new Exception('$what: exit $actual, expected $expected');
}

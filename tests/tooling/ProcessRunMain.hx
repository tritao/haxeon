import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import runtime.ValueText;
import std.Exception;
import std.process.Environment;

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
	}

	static function expect(actual:Int, expected:Int, what:String):Void
		if (actual != expected)
			throw new Exception('$what: exit $actual, expected $expected');
}

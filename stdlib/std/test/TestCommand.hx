package std.test;

#if wasm
#error "std.test.TestCommand is not available on Wasm: it reads the command line of a host process"
#end
import std.io.Stdio;
import std.process.ArgumentParser;
import std.process.Environment;
import std.text.Numbers;

/** The command line of a tests program: what the entry `haxeon test` writes runs its tests through. */
class TestCommand {
	/** The seconds a test may run before the run stops, reported as timed out, unless `--timeout` says otherwise. */
	public static inline final DEFAULT_TIMEOUT_SECONDS = 120;

	/**
	 * Runs `tests` as the program's command line asks: `--filter TEXT` runs only those whose name holds the text,
	 * `--timeout SECONDS` limits each test's time (0: without limit), `--help` describes the options. Answers the exit
	 * status: 0 when every test run passed, 1 when one failed, 2 for a bad command line.
	 */
	public static function main(tests:Array<TestCase>):Int {
		var parser = new ArgumentParser("tests", "Runs the tests of this project.").option("filter",
			"run only the tests whose name holds this text", "f", "").option("timeout",
			"end the run when a test takes longer than this many seconds; 0 sets no limit", "t",
			'$DEFAULT_TIMEOUT_SECONDS');
		return switch parser.parse(Environment.arguments()) {
			case Ok(parsed):
				switch Numbers.parseFloat(parsed.value("timeout") ?? "") {
					case Ok(seconds) if (seconds >= 0): TestRun.run(tests, parsed.value("filter") ?? "", seconds);
					case _:
						_ = Stdio.stderr()
							.writeText('tests: --timeout takes a number of seconds, 0 or more\n${parser.help()}');
						2;
				}
			case Err(HelpRequested):
				_ = Stdio.stdout().writeText(parser.help());
				0;
			case Err(error):
				_ = Stdio.stderr().writeText('tests: $error\n${parser.help()}');
				2;
		};
	}
}

package std.test;

#if wasm
#error "std.test.TestCommand is not available on Wasm: it reads the command line of a host process"
#end
import std.io.Stdio;
import std.process.ArgumentParser;
import std.process.Environment;

/** The command line of a tests program: what the entry `haxeon test` writes runs its tests through. */
class TestCommand {
	/**
	 * Runs `tests` as the program's command line asks: `--filter TEXT` runs only those whose name holds the text, `--help`
	 * describes the options. Answers the exit status: 0 when every test run passed, 1 when one failed, 2 for a bad command line.
	 */
	public static function main(tests:Array<TestCase>):Int {
		var parser = new ArgumentParser("tests", "Runs the tests of this project.").option("filter",
			"run only the tests whose name holds this text", "f", "");
		return switch parser.parse(Environment.arguments()) {
			case Ok(parsed): TestRun.run(tests, parsed.value("filter") ?? "");
			case Err(HelpRequested):
				_ = Stdio.stdout().writeText(parser.help());
				0;
			case Err(error):
				_ = Stdio.stderr().writeText('tests: $error\n${parser.help()}');
				2;
		};
	}
}

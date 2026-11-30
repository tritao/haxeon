package std.test;

import std.io.Stdio;

/**
 * Runs tests one after another and reports them on the standard output: each failed test by name with its failures, then
 * how many passed and failed, on every target. `haxeon test` runs the tests it finds through `TestCommand`, which reads the
 * command line; a program may call `run` with tests of its own.
 */
class TestRun {
	static var failures:Null<Array<Failure>>;

	/**
	 * Runs each test in `tests` whose name holds `filter` (every one when it is empty), and answers the exit status: 0 when
	 * every test run passed, 1 when one failed.
	 */
	public static function run(tests:Array<TestCase>, filter:String = ""):Int {
		var passed = 0, failed = 0, output = Stdio.stdout();
		for (test in tests) {
			if (filter.length > 0 && test.name.indexOf(filter) < 0)
				continue;
			var recorded:Array<Failure> = [];
			failures = recorded;
			try {
				test.run();
			} catch (thrown:Exception) {
				recorded.push(new Failure('threw ${thrown.details()}', null));
			}
			failures = null;
			if (recorded.length == 0) {
				passed++;
				continue;
			}
			failed++;
			var text = 'FAIL ${test.name}\n';
			for (failure in recorded) {
				var at = failure.location;
				text += at == null
					? '  ${failure.message}\n' : '  ${at.fileName}:${at.lineNumber}: ${failure.message}\n';
			}
			_ = output.writeText(text);
		}
		_ = output.writeText('$passed passed, $failed failed\n');
		_ = output.flush();
		return failed == 0 ? 0 : 1;
	}

	/** Records a failure on the test running; outside a test run it throws, as a check that could not be reported. */
	@:allow(std.test.Expect) static function record(message:String, location:Null<SourceLocation>):Void {
		var current = failures;
		if (current == null)
			throw new Exception(location == null ? message : '${location.fileName}:${location.lineNumber}: $message');
		current.push(new Failure(message, location));
	}
}
